# frozen_string_literal: true

require "tmpdir"
require_relative "../model/spec_helper"

RSpec.describe InvoiceRules do
  let(:placeholder_file) { "overrides/billing/invoice_issuers.yml" }

  def billing_info(country:, tax_id: "", valid_vat: nil, invoice_from: nil)
    bi = BillingInfo.create(stripe_id: "cs_#{SecureRandom.hex(4)}", valid_vat:, invoice_from:)
    allow(bi).to receive(:stripe_data).and_return({"country" => country, "tax_id" => tax_id})
    bi
  end

  describe ".load_issuers" do
    it "loads the default issuers file, and returns it deeply frozen" do
      config = described_class.load_issuers("config/invoice_issuers.yml")
      expect(config["default_issuer"]).to eq "inc"
      expect(config["eu_issuer"]).to eq "bv"
      expect(config.dig("issuers", "bv", "vat", "home_rate")).to eq 21
      expect(config.dig("issuers", "bv", "info")).to be_frozen
    end

    it "loads the placeholder issuers file" do
      config = described_class.load_issuers(placeholder_file)
      expect(config["issuers"].keys).to eq ["example"]
      expect(config.dig("issuers", "example", "info", "footer")).to be_frozen
    end

    {
      "--- []\n" => "issuers must be a non-empty mapping",
      "issuers: {}\n" => "issuers must be a non-empty mapping",
      "default_issuer: Bad\nissuers: {Bad: {info: {name: x}}}\n" => "invalid issuer key \"Bad\"",
      "default_issuer: a\nissuers: {a: {info: {}}}\n" => "issuer a has no info.name",
      "default_issuer: a\nissuers: {a: x}\n" => "issuer a has no info.name",
      "default_issuer: a\nissuers: {a: {name: x}}\n" => "issuer a has no info.name",
      "default_issuer: a\nissuers: {a: {info: {name: x}, vat: {rule: us}}}\n" => "issuer a has an unknown VAT rule \"us\"",
      "default_issuer: a\nissuers: {a: {info: {name: x}, vat: {rule: eu, home_rate: 20}}}\n" => "issuer a has no vat.home_country",
      "default_issuer: a\nissuers: {a: {info: {name: x}, vat: {rule: eu, home_country: XX}}}\n" => "issuer a has no numeric vat.home_rate",
      "default_issuer: a\nissuers: {a: {info: {name: x}, bank_transfer: {eur: {}}}}\n" => "issuer a has no bank_transfer.usd",
      "default_issuer: b\nissuers: {a: {info: {name: x}}}\n" => "default_issuer must name an issuer",
      "default_issuer: a\neu_issuer: b\nissuers: {a: {info: {name: x}}}\n" => "eu_issuer must name an issuer",
    }.each do |yaml, message|
      it "rejects a file where #{message}" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, "issuers.yml")
          File.write(path, yaml)
          expect { described_class.load_issuers(path) }.to raise_error(RuntimeError, "invalid invoice issuers file #{path}: #{message}")
        end
      end
    end
  end

  describe "with the default issuers" do
    it "falls back to the default issuer for an unknown invoice_from" do
      expect(described_class.issuer_info("unknown")[:name]).to eq "Ubicloud Inc."
    end

    it "uses the USD bank transfer details for EUR invoices of an issuer without EUR details" do
      expect(described_class.bank_transfer_info("inc", true)["Beneficiary"]).to eq "Ubicloud Inc."
    end

    it "returns the home country VAT rule only for customers in the home country" do
      expect(described_class.home_country_vat(billing_info(country: "NL"))["home_rate"]).to eq 21
      expect(described_class.home_country_vat(billing_info(country: "DE"))).to be_nil
    end
  end

  describe "with the placeholder issuer" do
    before do
      allow(described_class).to receive(:issuers).and_return(described_class.load_issuers(placeholder_file))
    end

    it "issues every invoice from the default issuer, without VAT or bank transfer details" do
      bi = billing_info(country: "DE")
      invoice_from = described_class.invoice_from(bi, true)
      expect(invoice_from).to eq "example"
      expect(described_class.issuer_info(invoice_from)).to include(name: "Example Cloud Ltd", trade_id_label: "Registration number")
      expect(described_class.bank_transfer_info(invoice_from, true)).to be_nil
      expect(described_class.vat_info(bi, invoice_from:, cost: 100)).to be_nil
      expect(described_class.home_country_vat(bi)).to be_nil
    end
  end

  describe "with an EU issuer of another home country" do
    before do
      config = described_class.load_issuers("config/invoice_issuers.yml")
      issuers = config["issuers"].merge("eu2" => {"info" => {"name" => "Example EU"}, "vat" => {"rule" => "eu", "home_country" => "DE", "home_rate" => 19}})
      allow(described_class).to receive(:issuers).and_return(config.merge("eu_issuer" => "eu2", "issuers" => issuers))
    end

    it "charges the home rate in the home country and reverses VAT for validated VAT IDs elsewhere" do
      de = billing_info(country: "DE", tax_id: "DE123", valid_vat: true)
      nl = billing_info(country: "NL", tax_id: "NL123", valid_vat: true)
      expect(described_class.invoice_from(de, false)).to eq "eu2"
      expect(described_class.vat_info(de, invoice_from: "eu2", cost: 100)).to eq({rate: 19, reversed: false, eur_rate: nil})
      expect(described_class.vat_info(nl, invoice_from: "eu2", cost: 100)).to eq({rate: 0, reversed: true})
      expect(described_class.home_country_vat(de)["home_rate"]).to eq 19
    end
  end
end
