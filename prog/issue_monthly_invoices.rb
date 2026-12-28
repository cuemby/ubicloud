# frozen_string_literal: true

# Issues the invoices of each month once it has closed, one per project
# with billing records in the month, and charges them. It does nothing
# unless MONTHLY_INVOICING_ENABLED and STRIPE_SECRET_KEY are both set.
class Prog::IssueMonthlyInvoices < Prog::Base
  # Projects invoiced per run of the issue label, so that each run stays
  # well within the time a label may take.
  BATCH_SIZE = 10

  # How long after a month ends its invoices are issued, so that the
  # billing records of its last hours are complete.
  ISSUE_DELAY = 6 * 60 * 60

  frame_accessor :month, :invoiced_month, :last_invoice_id

  # Invoice#charge commits an invoice's status as soon as Stripe takes
  # the payment, as it does from the admin site, so a run that fails
  # afterwards cannot roll it back and charge the invoice again.
  def transaction_around_run?
    false
  end

  def self.enabled?
    Config.monthly_invoicing_enabled && !Config.stripe_secret_key.nil?
  end

  # The last month that closed at least ISSUE_DELAY ago, as "YYYY-MM".
  def self.closed_month(now)
    time = now - ISSUE_DELAY
    Date.new(time.year, time.month).prev_month.strftime("%Y-%m")
  end

  def begin_time
    Time.utc(*month.split("-").map!(&:to_i))
  end

  def end_time
    next_month = begin_time.to_date.next_month
    Time.utc(next_month.year, next_month.month)
  end

  # Months are invoiced in order, one at a time: an unfinished month is
  # resumed, and a finished one is followed by the month after it, as
  # soon as that month has closed.
  label def wait
    if self.class.enabled?
      hop_issue if month && month != invoiced_month

      closed_month = self.class.closed_month(Time.now.utc)
      next_month = invoiced_month ? Date.strptime(invoiced_month, "%Y-%m").next_month.strftime("%Y-%m") : closed_month
      if next_month <= closed_month
        self.month = next_month
        self.last_invoice_id = nil
        hop_issue
      end
    end

    nap 60 * 60
  end

  label def issue
    hop_wait unless self.class.enabled?

    if (error = InvoiceRules.issuers_config_error)
      Clog.emit("Monthly invoicing refused", {monthly_invoicing_refused: {month:, error:}})
      nap 60 * 60
    end

    unless (eur_rate = Config.monthly_invoicing_eur_rate)
      Clog.emit("Monthly invoicing needs MONTHLY_INVOICING_EUR_RATE", {monthly_invoicing_no_eur_rate: {month:}})
      nap 60 * 60
    end

    range = Sequel.pg_range(begin_time...end_time)
    project_ids = BillingRecord
      .where { Sequel.pg_range(it.span).overlaps(range) }
      .exclude(project_id: Invoice.where(begin_time:).select(:project_id))
      .distinct
      .order(:project_id)
      .limit(BATCH_SIZE)
      .select_map(:project_id)

    hop_charge if project_ids.empty?

    # Each run issues the invoices of a batch in one transaction, so a
    # failed run issues none of them, and a project with an invoice for
    # the month is never invoiced again.
    start_transaction do
      invoices = InvoiceGenerator.new(begin_time, end_time, save_result: true, project_ids:, eur_rate:).run
      Clog.emit("Issued monthly invoices", {monthly_invoices_issued: {month:, count: invoices.length}})

      # The generator invoices every project with billing records in the
      # month, so this only guards against looping without progress.
      hop_charge if invoices.empty?

      nap 0
    end
  end

  label def charge
    hop_wait unless self.class.enabled?

    ds = Invoice.where(begin_time:, status: "unpaid").order(:id)
    ds = ds.where { it.id > last_invoice_id } if last_invoice_id

    unless (invoice = ds.first)
      Clog.emit("Charged monthly invoices", {monthly_invoices_charged: {month:}})
      self.invoiced_month = month
      hop_wait
    end

    # Each run charges one invoice, and moves past it whatever the
    # outcome, so an invoice is charged once per month's run.
    # Invoice#charge logs and emails failed charges itself, and records
    # them on the invoice.
    self.last_invoice_id = invoice.id

    # Each update of the invoice commits on its own, see
    # transaction_around_run?.
    allow_database_modifications!
    invoice.use_transactions = false
    begin
      invoice.charge
    rescue => ex
      Clog.emit("Could not charge monthly invoice", Util.exception_to_hash(ex, into: {invoice: invoice.ubid}))
    end

    nap 0
  end
end
