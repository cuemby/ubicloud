# frozen_string_literal: true

require "stripe"
require_relative "../model/spec_helper"

RSpec.describe Prog::IssueMonthlyInvoices do
  subject(:prog) { described_class.new(Strand.create(prog: "IssueMonthlyInvoices", label: "wait")) }

  let(:begin_time) { Time.utc(2026, 11) }
  let(:end_time) { Time.utc(2026, 12) }

  def enable
    allow(Config).to receive_messages(monthly_invoicing_enabled: true, stripe_secret_key: "secret_key", monthly_invoicing_eur_rate: 0.9)
  end

  def create_billing_record(project, span, amount: 2)
    BillingRecord.create(
      project_id: project.id,
      resource_id: SecureRandom.uuid,
      resource_name: "test",
      span: Sequel::Postgres::PGRange.new(*span),
      billing_rate_id: BillingRate.from_resource_properties("VmVCpu", "standard", "hetzner-hel1")["id"],
      amount:,
    )
  end

  def create_invoice(project, status: "unpaid", begin_time: self.begin_time, cost: 0.1, billing_info_id: nil)
    content = {"cost" => cost, "subtotal" => cost, "credit" => 0, "discount" => 0, "resources" => [], "billing_info" => {"id" => billing_info_id}}
    next_month = begin_time.to_date.next_month
    Invoice.create(project_id: project.id, invoice_number: SecureRandom.hex(4), begin_time:, end_time: Time.utc(next_month.year, next_month.month), content:, status:)
  end

  describe ".enabled?" do
    it "is false by default" do
      expect(described_class.enabled?).to be false
    end

    it "is false without Stripe, even if MONTHLY_INVOICING_ENABLED is set" do
      allow(Config).to receive(:monthly_invoicing_enabled).and_return(true)
      expect(described_class.enabled?).to be false
    end

    it "is false without MONTHLY_INVOICING_ENABLED, even if Stripe is configured" do
      allow(Config).to receive(:stripe_secret_key).and_return("secret_key")
      expect(described_class.enabled?).to be false
    end

    it "is true if MONTHLY_INVOICING_ENABLED is set and Stripe is configured" do
      enable
      expect(described_class.enabled?).to be true
    end
  end

  describe ".closed_month" do
    it "returns the last month that closed at least ISSUE_DELAY ago" do
      expect(described_class.closed_month(Time.utc(2026, 12, 1, 5))).to eq "2026-10"
      expect(described_class.closed_month(Time.utc(2026, 12, 1, 6))).to eq "2026-11"
      expect(described_class.closed_month(Time.utc(2027, 1, 15))).to eq "2026-12"
    end
  end

  describe "#wait" do
    it "naps without doing anything if it is not enabled" do
      expect { prog.wait }.to nap(60 * 60)
      expect(prog.month).to be_nil
    end

    it "hops to issue for a closed month whose invoices it has not issued" do
      enable
      expect(Time).to receive(:now).and_return(Time.utc(2026, 12, 2)).at_least(:once)
      prog.last_invoice_id = "00000000-0000-0000-0000-000000000000"
      expect { prog.wait }.to hop("issue")
      expect(prog.month).to eq "2026-11"
      expect(prog.last_invoice_id).to be_nil
    end

    it "naps if it has issued the invoices of the last closed month" do
      enable
      expect(Time).to receive(:now).and_return(Time.utc(2026, 12, 2)).at_least(:once)
      prog.invoiced_month = "2026-11"
      expect { prog.wait }.to nap(60 * 60)
    end

    it "hops to issue for the month after the last invoiced one, even if later months have closed" do
      enable
      expect(Time).to receive(:now).and_return(Time.utc(2027, 2, 2)).at_least(:once)
      prog.month = prog.invoiced_month = "2026-11"
      prog.last_invoice_id = "00000000-0000-0000-0000-000000000000"
      expect { prog.wait }.to hop("issue")
      expect(prog.month).to eq "2026-12"
      expect(prog.last_invoice_id).to be_nil
    end

    it "resumes an unfinished month, even if later months have closed" do
      enable
      prog.month = "2026-11"
      prog.invoiced_month = "2026-10"
      prog.last_invoice_id = "00000000-0000-0000-0000-000000000000"
      expect { prog.wait }.to hop("issue")
      expect(prog.month).to eq "2026-11"
      expect(prog.last_invoice_id).to eq "00000000-0000-0000-0000-000000000000"
    end

    it "does not resume an unfinished month if it is not enabled" do
      prog.month = "2026-11"
      expect { prog.wait }.to nap(60 * 60)
    end
  end

  describe "catching up on months" do
    let(:project) { Project.create(name: "project") }

    def wait_at(time)
      allow(Time).to receive(:now).and_return(time)
      prog.wait
    ensure
      allow(Time).to receive(:now).and_call_original
    end

    def finish_month
      expect { prog.issue }.to nap(0)
      expect { prog.issue }.to hop("charge")
      expect { prog.charge }.to nap(0)
      expect { prog.charge }.to hop("wait")
    end

    before do
      create_billing_record(project, [begin_time, nil], amount: 0)
    end

    it "invoices each month in order after MONTHLY_INVOICING_EUR_RATE is set late" do
      enable
      allow(Config).to receive(:monthly_invoicing_eur_rate).and_return(nil)
      expect { wait_at(Time.utc(2026, 12, 2)) }.to hop("issue")
      expect { prog.issue }.to nap(60 * 60)
      expect { prog.issue }.to nap(60 * 60)

      allow(Config).to receive(:monthly_invoicing_eur_rate).and_return(0.9)
      finish_month
      expect(prog.invoiced_month).to eq "2026-11"

      expect { wait_at(Time.utc(2027, 2, 2)) }.to hop("issue")
      expect(prog.month).to eq "2026-12"
      finish_month
      expect(prog.invoiced_month).to eq "2026-12"

      expect { wait_at(Time.utc(2027, 2, 2)) }.to hop("issue")
      expect(prog.month).to eq "2027-01"
      finish_month
      expect { wait_at(Time.utc(2027, 2, 2)) }.to nap(60 * 60)

      expect(Invoice.where(project_id: project.id).select_order_map(:begin_time)).to eq [Time.utc(2026, 11), Time.utc(2026, 12), Time.utc(2027, 1)]
      expect(Invoice.select_map(:status)).to all(eq("below_minimum_threshold"))
    end

    it "resumes a month whose invoices it was issuing when it was turned off" do
      enable
      expect { wait_at(Time.utc(2026, 12, 2)) }.to hop("issue")
      allow(Config).to receive(:monthly_invoicing_enabled).and_return(false)
      expect { prog.issue }.to hop("wait")

      enable
      expect { wait_at(Time.utc(2027, 1, 2)) }.to hop("issue")
      expect(prog.month).to eq "2026-11"
      finish_month
      expect(prog.invoiced_month).to eq "2026-11"

      expect { wait_at(Time.utc(2027, 1, 2)) }.to hop("issue")
      expect(prog.month).to eq "2026-12"
    end

    it "resumes a month whose invoices it was charging when it was turned off" do
      enable
      project2 = Project.create(name: "project2")
      create_billing_record(project2, [begin_time, nil], amount: 0)
      expect { wait_at(Time.utc(2026, 12, 2)) }.to hop("issue")
      expect { prog.issue }.to nap(0)
      expect { prog.issue }.to hop("charge")
      expect { prog.charge }.to nap(0)
      charged_id = prog.last_invoice_id
      allow(Config).to receive(:stripe_secret_key).and_return(nil)
      expect { prog.charge }.to hop("wait")

      enable
      expect { wait_at(Time.utc(2027, 1, 2)) }.to hop("issue")
      expect(prog.month).to eq "2026-11"
      expect(prog.last_invoice_id).to eq charged_id
      expect { prog.issue }.to hop("charge")
      expect { prog.charge }.to nap(0)
      expect { prog.charge }.to hop("wait")
      expect(prog.invoiced_month).to eq "2026-11"
      expect(Invoice.where(begin_time:).select_map(:status)).to all(eq("below_minimum_threshold"))

      expect { wait_at(Time.utc(2027, 1, 2)) }.to hop("issue")
      expect(prog.month).to eq "2026-12"
    end
  end

  describe "#issue" do
    let(:project1) { Project.create(name: "project1") }
    let(:project2) { Project.create(name: "project2") }
    let(:project3) { Project.create(name: "project3") }

    before do
      prog.month = "2026-11"
    end

    it "hops to wait if it is no longer enabled" do
      expect { prog.issue }.to hop("wait")
    end

    it "naps without issuing invoices if MONTHLY_INVOICING_EUR_RATE is not set" do
      enable
      allow(Config).to receive(:monthly_invoicing_eur_rate).and_return(nil)
      create_billing_record(project1, [begin_time, end_time])
      expect(Clog).to receive(:emit).with("Monthly invoicing needs MONTHLY_INVOICING_EUR_RATE", {monthly_invoicing_no_eur_rate: {month: "2026-11"}}).and_call_original
      expect { prog.issue }.to nap(60 * 60)
      expect(Invoice.count).to eq 0
    end

    it "naps without issuing invoices with another brand and the shipped invoice issuers" do
      enable
      allow(Config).to receive(:product_name).and_return("Example Cloud")
      create_billing_record(project1, [begin_time, end_time])
      expect(Clog).to receive(:emit).with("Monthly invoicing refused", {monthly_invoicing_refused: {month: "2026-11", error: a_string_including("INVOICE_ISSUERS_FILE")}}).and_call_original
      expect { prog.issue }.to nap(60 * 60)
      expect(Invoice.count).to eq 0
    end

    it "issues one invoice per project with billing records in the month, once" do
      enable
      create_billing_record(project1, [begin_time - 3600, begin_time + 3600])
      create_billing_record(project1, [begin_time + 7200, nil])
      create_billing_record(project2, [end_time - 3600, end_time + 3600])
      create_billing_record(project3, [end_time, end_time + 3600])
      create_invoice(project2, begin_time: Time.utc(2026, 10))

      expect { prog.issue }.to nap(0)
      invoices = Invoice.where(begin_time:).all
      expect(invoices.map(&:project_id)).to contain_exactly(project1.id, project2.id)
      expect(invoices.map(&:end_time)).to all(eq(end_time))
      expect(invoices.map { it.content["invoice_version"] }).to all(eq(InvoiceGenerator::CURRENT_INVOICE_VERSION))

      expect { prog.issue }.to hop("charge")
      expect(Invoice.where(begin_time:).count).to eq 2
    end

    it "skips projects that already have an invoice for the month" do
      enable
      create_billing_record(project1, [begin_time, end_time])
      invoice = create_invoice(project1)

      expect { prog.issue }.to hop("charge")
      expect(Invoice.where(begin_time:).select_map(:id)).to eq [invoice.id]
    end

    it "hops to charge if the generator issues no invoices" do
      enable
      create_billing_record(project1, [begin_time, end_time])
      generator = instance_double(InvoiceGenerator, run: [])
      expect(InvoiceGenerator).to receive(:new).with(begin_time, end_time, save_result: true, project_ids: [project1.id], eur_rate: 0.9).and_return(generator)
      expect { prog.issue }.to hop("charge")
    end
  end

  describe "#charge" do
    let(:project) { Project.create(name: "project") }

    before do
      prog.month = "2026-11"
    end

    it "hops to wait if it is no longer enabled" do
      expect { prog.charge }.to hop("wait")
    end

    it "charges each unpaid invoice of the month once, and records the month as invoiced" do
      enable
      below_threshold = create_invoice(project)
      paid = create_invoice(project, status: "paid")
      other_month = create_invoice(project, begin_time: Time.utc(2026, 10))

      expect { prog.charge }.to nap(0)
      expect(below_threshold.reload.status).to eq "below_minimum_threshold"
      expect(paid.reload.status).to eq "paid"
      expect(other_month.reload.status).to eq "unpaid"
      expect(prog.last_invoice_id).to eq below_threshold.id

      expect(Clog).to receive(:emit).with("Charged monthly invoices", {monthly_invoices_charged: {month: "2026-11"}}).and_call_original
      expect { prog.charge }.to hop("wait")
      expect(prog.invoiced_month).to eq "2026-11"
    end

    it "keeps the status of a charged invoice if the run fails afterwards" do
      enable
      invoice = create_invoice(project)
      prog.strand.label = "charge"

      expect { prog.run { raise "run failed" } }.to raise_error(RuntimeError, "run failed")
      expect(invoice.reload.status).to eq "below_minimum_threshold"

      prog.last_invoice_id = nil
      expect { prog.charge }.to hop("wait")
    end

    it "charges one invoice per run, in id order" do
      enable
      first, second = Array.new(2) { create_invoice(project) }.sort_by(&:id)

      expect { prog.charge }.to nap(0)
      expect(first.reload.status).to eq "below_minimum_threshold"
      expect(second.reload.status).to eq "unpaid"
      expect(prog.last_invoice_id).to eq first.id

      expect { prog.charge }.to nap(0)
      expect(second.reload.status).to eq "below_minimum_threshold"
      expect(prog.last_invoice_id).to eq second.id

      expect { prog.charge }.to hop("wait")
    end

    it "logs an invoice whose charge fails, charges the others, and does not retry it" do
      enable
      billing_info = BillingInfo.create(stripe_id: "cs_1234567890")
      PaymentMethod.create(billing_info_id: billing_info.id, stripe_id: "pm_1", order: 1)
      failing = create_invoice(project, cost: 10, billing_info_id: billing_info.id)
      below_threshold = create_invoice(project)
      payment_intents = instance_double(Stripe::PaymentIntentService)
      allow(StripeClient).to receive(:payment_intents).and_return(payment_intents)
      expect(payment_intents).to receive(:create).once.and_raise(Stripe::APIConnectionError.new("connection failed"))
      expect(Clog).to receive(:emit).with("Could not charge monthly invoice", hash_including(invoice: failing.ubid)).and_call_original
      allow(Clog).to receive(:emit).and_call_original

      2.times { expect { prog.charge }.to nap(0) }
      expect(failing.reload.status).to eq "unpaid"
      expect(below_threshold.reload.status).to eq "below_minimum_threshold"

      expect { prog.charge }.to hop("wait")
      expect(failing.reload.status).to eq "unpaid"
    end
  end
end
