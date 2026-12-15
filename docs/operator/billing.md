# Billing

The control plane records what each project uses as billing records,
prices them with billing rates, and turns them into a monthly invoice
per project. It charges invoices through Stripe. This page covers the
parts an operator configures: the rates, who issues invoices and how
VAT is charged, the invoice PDF, the monthly invoicing job, and Stripe.

Every setting is read from the environment, like `BASE_URL`. With none
of them set, a control plane bills exactly as the Ubicloud managed
service does.

## Turning billing on and off

Billing is on when `STRIPE_SECRET_KEY` is set, and off otherwise. With
billing off:

- usage is still recorded as billing records;
- the console's billing page only says "Billing is not enabled. Set
  STRIPE_SECRET_KEY to enable billing.", and the billing API endpoints
  return the same message with status 501, so customers cannot add
  billing details or payment methods, or see invoices;
- `Invoice#charge` charges nothing, it only logs that billing is off;
- the monthly invoicing job does not run.

The local lab runs with billing off.

## Billing rates

A billing rate is the price of one unit of a resource type and family in
a location, from a point in time. Billing records refer to a rate by its
id, so a rate that billing records use must never be changed or removed:
to change a price, add a row with a later `active_from`. The rate in
effect at a time is the matching row with the latest `active_from`
before it.

Rates are read from the YAML files in `config/billing_rates/`. Each file
is a list of rows like this one:

```yaml
- { id: 00b7a069-84f6-449f-821e-39ef09c1d95f, resource_type: VmVCpu, resource_family: standard, location: example-loc1, unit_price: 0.0000010000, billed_by: duration, active_from: 2026-01-01T00:00:00Z, byoc: false }
```

| Key | Meaning |
| --- | --- |
| `id` | A UUID unique among all rates |
| `resource_type` | What is billed, such as `VmVCpu`, `VmStorage`, `IPAddress`, `PostgresVCpu` or `PostgresStorage` |
| `resource_family` | The family or size class the price applies to, such as `standard` |
| `location` | The location's `name`, or `global` for resources not tied to a location |
| `unit_price` | Price in USD per unit per minute for `billed_by: duration`, or per unit used for `billed_by: amount` |
| `billed_by` | `duration` or `amount` |
| `active_from` | When the price takes effect |
| `byoc` | Whether the price applies to locations in the customer's own cloud account |

The files in `config/billing_rates/` cover the locations of the Ubicloud
managed service. To bill for other locations without editing them, set
`BILLING_RATES_EXTRA_DIR` to a directory of more files in the same
format. Their rows are added to the upstream ones. The control plane
fails to start if two rows have the same id.

`overrides/billing/billing_rates/example.yml` has placeholder rates for
a placeholder location, `example-loc1`. Its prices are not real.

Creating a virtual machine fails if its location has no `VmVCpu` rate
for its family, and other resources need rates to be billed, so add the
rates of a location before offering it.

## Invoice issuers

The issuer is the company named on an invoice as its sender. Issuers are
read from `config/invoice_issuers.yml`, or from the file
`INVOICE_ISSUERS_FILE` points at. The default file holds the two issuers
of the Ubicloud managed service. The control plane fails to start if the
file is invalid, and the error names the problem.

```yaml
default_issuer: example
eu_issuer: example_eu   # optional

issuers:
  example:
    info:
      name: Example Cloud Ltd
      address: 1 Example Street
      country: US          # ISO 3166 alpha-2 code
      city: Example City
      state: CA            # optional
      postal_code: "00000"
      tax_id: "123"        # optional
      trade_id: "456"      # optional
      trade_id_label: Registration number  # optional, default "CCI/KVK ID"
      in_eu_vat: false     # labels tax_id "VAT ID" instead of "Tax ID"
      footer:              # optional lines printed at the end of the PDF
        - A line of text.
    vat:                   # optional, see below
      rule: eu
      home_country: NL
      home_country_name: the Netherlands
      home_rate: 21
    bank_transfer:         # optional
      usd:
        Beneficiary: Example Cloud Ltd
        Account number: "000000"
      eur:                 # optional, usd is used if missing
        Beneficiary: Example Cloud Ltd
        IBAN: XX00 0000 0000 0000
```

Issuer keys are lower case letters, digits and underscores, at most 32
characters.

An invoice's issuer is chosen in this order:

1. the issuer named in the `invoice_from` column of the project's
   billing info, if set (there is no console or admin control for it);
2. `eu_issuer`, if set, for customers in the EU VAT area and for invoices
   in EUR;
3. `default_issuer`.

An `invoice_from` naming an issuer the file does not have falls back to
`default_issuer`.

The issuer's `info`, its bank transfer details and the VAT charged are
copied into each invoice when it is issued. Changing the file changes
invoices issued afterwards, not those already issued.

`overrides/billing/invoice_issuers.yml` is a placeholder issuer for
testing. It has no tax or bank details, so its invoices carry no VAT and
no bank transfer instructions.

### Keeping your issuer details private

Keep the file with your real issuers, with their tax ids and bank
details, in a private location outside the repository, and never commit
it. Provide it to the control plane from your deployment's secrets, for
example as a mounted file, and point `INVOICE_ISSUERS_FILE` at it.

If any of `PRODUCT_NAME`, `SUPPORT_EMAIL` or `WEBSITE_URL` differs from
its default but the issuers are still those of the default file
(`INVOICE_ISSUERS_FILE` is unset, or names a copy of the default file),
the control plane refuses to issue invoices, so that customers are never
sent invoices with the Ubicloud managed service's bank details. Saving
invoices with `InvoiceGenerator` raises an error naming
`INVOICE_ISSUERS_FILE`, and the monthly invoicing job logs "Monthly
invoicing refused" every hour instead of issuing invoices. With the
default brand settings nothing is refused.

### Bank transfer

Invoices of customers without a payment method are due in 30 days and
show the issuer's bank transfer details for the invoice's currency, with
the rows in the order of the file. When the monthly job charges such an
invoice, it is marked as waiting for the transfer. An issuer without
`bank_transfer` prints no details, and such invoices are charged like the
others: with no payment method, the charge fails and the customer is
emailed.

## VAT

An issuer without `vat` charges no VAT. The only VAT rule so far is
`eu`, the rule of an issuer established in an EU member state:

- customers outside the EU VAT area are charged no VAT;
- customers with a VAT ID from a country other than `home_country`,
  validated in the EU's VIES service, are charged no VAT, and the invoice
  states that VAT is subject to reverse charge;
- other customers in the EU VAT area are charged `home_rate` percent, or
  their own country's standard rate once
  `ANNUAL_NON_DUTCH_EU_SALES_EXCEED_THRESHOLD` is `true` (the setting is
  named after the default issuer's home country, but applies to any
  `eu` issuer);
- no VAT is charged on invoices below `MINIMUM_INVOICE_CHARGE_THRESHOLD`
  (default `0.5`, in USD).

When a customer in the EU enters a VAT ID, the control plane checks it
in VIES in the background, and emails the customer, with a copy to
`INVALID_VAT_NOTIFICATION_EMAIL` if set, when it is not valid.

The billing page tells customers in `home_country` of `eu_issuer` that
`home_rate` percent VAT is collected from customers in
`home_country_name`.

Other tax regimes need a new rule in `InvoiceRules#vat_info`.

## Invoice PDF

Invoice PDFs show the logo at `LOGO_PATH` (see [Branding](branding.md)),
the issuer's `info`, the customer's billing details, the line items and
totals, the issuer's bank transfer details when the invoice has them,
and the issuer's `footer`. Their file name starts with `PRODUCT_NAME`.

When an invoice is charged, its PDF is stored in the S3 compatible
bucket `INVOICES_BUCKET_NAME` (default `ubicloud-invoices`) at
`INVOICES_BLOB_STORAGE_ENDPOINT`, with the credentials
`INVOICES_BLOB_STORAGE_ACCESS_KEY` and `INVOICES_BLOB_STORAGE_SECRET_KEY`,
and emailed to the customer. The storage keys of PDFs always start with
`Ubicloud-`, whatever `PRODUCT_NAME` is, so that stored PDFs are not lost
when it changes.

## Monthly invoicing job

`Prog::IssueMonthlyInvoices` issues and charges the invoices of each
month. It runs only when both of these are set:

| Variable | Default | Meaning |
| --- | --- | --- |
| `MONTHLY_INVOICING_ENABLED` | `false` | Turns the job on |
| `STRIPE_SECRET_KEY` | not set | Turns billing on |

It also needs `MONTHLY_INVOICING_EUR_RATE`, the USD to EUR exchange rate
saved invoices use for EUR invoices and for the EUR amount of VAT. The
job does not issue invoices until it is set, and logs "Monthly invoicing
needs MONTHLY_INVOICING_EUR_RATE" every hour instead. It uses whatever
rate is set when it runs, so update it before the start of each month
if you invoice in EUR or charge VAT.

`respirate` creates the job's strand when it starts with the job
enabled, so restart `respirate` after enabling it. Unsetting either
setting stops the job at its next step; the strand stays and waits.

Six hours after a month ends, the job:

1. issues an invoice for the month to every project with billing records
   in it, ten projects per database transaction, skipping projects
   that already have an invoice for the month;
2. calls `Invoice#charge` once on each unpaid invoice of the month, one
   invoice per step, in id order. Each invoice is then paid, below the
   minimum charge, waiting for a bank transfer, or still unpaid if no
   payment method could be charged, in which case the customer is
   emailed;
3. records the month as done, and waits for the next one.

The job invoices months in order, one at a time. If a month is not done
before the next one closes, for example because
`MONTHLY_INVOICING_EUR_RATE` was not set or the job was turned off, the
job finishes that month first and then catches up on each later closed
month in turn, so no month is skipped.

The job can be stopped and restarted at any point; it resumes the month
it was working on. A project never gets
a second invoice for a month, and the job charges each invoice of a month
once: a failed charge is not retried, and must be retried from
the admin site. An error from one charge is logged as "Could not charge
monthly invoice", with the invoice's UBID, and the job goes on with the
next invoice.

The first time it runs, the job invoices the last month that closed at
least six hours earlier, which is the month before the one it is
enabled in. To start invoicing with one month's usage, enable the job
in the following month, after 06:00 UTC on its first day. For example,
enabling it on 10 December invoices November first, and enabling it on
10 November would invoice October.

Without the job, invoices can be issued by hand with `InvoiceGenerator`
and charged from the admin site, as before.

## Stripe

`STRIPE_SECRET_KEY` is the secret API key of the Stripe account that
holds the customers, payment methods and payments. A test mode key
works for trying billing out without moving money. The publishable key
is not needed: customers add payment methods through Stripe Checkout.
