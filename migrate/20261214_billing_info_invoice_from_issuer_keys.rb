# frozen_string_literal: true

Sequel.migration do
  # invoice_from names an issuer of INVOICE_ISSUERS_FILE, so allow any
  # issuer key instead of only the two default issuers.
  up do
    alter_table(:billing_info) do
      drop_constraint :valid_invoice_from
      add_constraint :valid_invoice_from, Sequel.like(:invoice_from, /^[a-z0-9_]{1,32}$/)
    end
  end

  down do
    alter_table(:billing_info) do
      drop_constraint :valid_invoice_from
      add_constraint :valid_invoice_from, invoice_from: %w[inc bv]
    end
  end
end
