# frozen_string_literal: true

require "yaml"

module InvoiceRules
  # Issuer keys are stored in billing_info.invoice_from, whose check
  # constraint allows the same keys.
  ISSUER_KEY_REGEXP = /\A[a-z0-9_]{1,32}\z/
  VAT_RULES = %w[eu].freeze

  # Loads and checks an invoice issuers file, in the format of
  # config/invoice_issuers.yml.
  def self.load_issuers(path)
    config = YAML.safe_load_file(path)
    error = ->(message) { fail "invalid invoice issuers file #{path}: #{message}" }

    issuers = config["issuers"] if config.is_a?(Hash)
    error.call("issuers must be a non-empty mapping") unless issuers.is_a?(Hash) && !issuers.empty?

    issuers.each do |key, issuer|
      error.call("invalid issuer key #{key.inspect}") unless ISSUER_KEY_REGEXP.match?(key.to_s)
      error.call("issuer #{key} has no info.name") unless issuer.is_a?(Hash) && issuer["info"].is_a?(Hash) && issuer["info"]["name"].is_a?(String)

      if (vat = issuer["vat"])
        error.call("issuer #{key} has an unknown VAT rule #{vat["rule"].inspect}") unless VAT_RULES.include?(vat["rule"])
        error.call("issuer #{key} has no vat.home_country") unless vat["home_country"].is_a?(String)
        error.call("issuer #{key} has no numeric vat.home_rate") unless vat["home_rate"].is_a?(Numeric)
      end

      if (bank_transfer = issuer["bank_transfer"])
        error.call("issuer #{key} has no bank_transfer.usd") unless bank_transfer["usd"].is_a?(Hash)
      end
    end

    error.call("default_issuer must name an issuer") unless issuers.key?(config["default_issuer"])
    if config.key?("eu_issuer") && !issuers.key?(config["eu_issuer"])
      error.call("eu_issuer must name an issuer")
    end

    deep_freeze(config)
  end

  def self.deep_freeze(obj)
    case obj
    when Hash
      obj.each_value { deep_freeze(it) }
    when Array
      obj.each { deep_freeze(it) }
    end
    obj.freeze
  end

  ISSUERS = load_issuers(Config.invoice_issuers_file)
  SHIPPED_ISSUERS = load_issuers(File.expand_path("../config/invoice_issuers.yml", __dir__))

  def self.issuers
    ISSUERS
  end

  # Why invoices must not be issued, or nil. The issuers shipped in
  # config/invoice_issuers.yml are Ubicloud's own, with its bank details,
  # so a control plane with its own brand refuses to issue invoices until
  # INVOICE_ISSUERS_FILE names a file with different issuers.
  def self.issuers_config_error
    if Branding.custom? && issuers == SHIPPED_ISSUERS
      "The invoice issuers are the defaults shipped in config/invoice_issuers.yml, " \
        "but the brand is not the default: set INVOICE_ISSUERS_FILE to a file with your own issuers"
    end
  end

  module_function

  def billing_info_content(bi)
    bi&.stripe_data&.merge({
      "id" => bi.id,
      "ubid" => bi.ubid,
      "in_eu_vat" => bi.in_eu_vat?,
    })
  end

  def invoice_from(bi, eur_invoice)
    config = InvoiceRules.issuers
    bi&.invoice_from || (((bi&.in_eu_vat? || eur_invoice) && config["eu_issuer"]) || config["default_issuer"])
  end

  # The issuer with the given key, or the default issuer if there is none.
  def issuer(invoice_from)
    config = InvoiceRules.issuers
    config["issuers"].fetch(invoice_from) { config["issuers"].fetch(config["default_issuer"]) }
  end

  def issuer_info(invoice_from)
    issuer(invoice_from)["info"].transform_keys(&:to_sym)
  end

  def bank_transfer_info(invoice_from, eur_invoice)
    return unless (bank_transfer = issuer(invoice_from)["bank_transfer"])

    ((eur_invoice && bank_transfer["eur"]) || bank_transfer["usd"]).dup
  end

  # The VAT rule of the issuer for customers in the EU VAT area, if the
  # customer's country is the issuer's home country.
  def home_country_vat(bi)
    return unless (eu_issuer = InvoiceRules.issuers["eu_issuer"])

    vat = issuer(eu_issuer)["vat"]
    vat if vat && bi.country.alpha2 == vat["home_country"]
  end

  def reverse_charge_tax_id?(bi, invoice_from)
    (tax_id = bi.stripe_data["tax_id"]) && !tax_id.empty? && bi.country.alpha2 != issuer(invoice_from).dig("vat", "home_country")
  end

  # The VAT to charge, under the "eu" rule, the only rule so far: customers
  # outside the EU VAT area are charged no VAT. Customers with a validated
  # VAT ID from outside the issuer's home country are charged no VAT,
  # subject to reverse charge. Other customers are charged the home rate,
  # or their own country's standard rate once
  # ANNUAL_NON_DUTCH_EU_SALES_EXCEED_THRESHOLD is set.
  def vat_info(bi, invoice_from:, cost:, eur_rate: nil)
    if bi&.in_eu_vat? && (vat = issuer(invoice_from)["vat"]) && cost >= Config.minimum_invoice_charge_threshold
      if reverse_charge_tax_id?(bi, invoice_from) && bi.valid_vat == true
        {rate: 0, reversed: true}
      else
        {rate: Config.annual_non_dutch_eu_sales_exceed_threshold ? bi.country.vat_rates["standard"] : vat["home_rate"], reversed: false, eur_rate:}
      end
    end
  end
end
