# frozen_string_literal: true

require "base64"
require "openssl"
require "rack/mime"

# Values derived from the branding settings in Config.
module Branding
  FAVICON_TYPES = {".ico" => "image/x-icon"}.freeze

  # How far each shade of the primary colour palette moves from
  # PRIMARY_COLOR, which is shade 600, towards white (positive) or black
  # (negative).
  PRIMARY_SHADES = {
    50 => 0.95, 100 => 0.9, 200 => 0.75, 300 => 0.6, 400 => 0.35, 500 => 0.15, 600 => 0,
    700 => -0.15, 800 => -0.3, 900 => -0.45, 950 => -0.65,
  }.freeze

  # The colours of the default palette, orange, used in emails, which cannot
  # use the console's CSS variables.
  DEFAULT_EMAIL_COLORS = {primary: "#ea580c", background: "#fef4ea"}.freeze

  # The defaults in config.rb of the settings that identify the brand.
  DEFAULT_BRAND = {
    product_name: "Ubicloud",
    support_email: "support@ubicloud.com",
    website_url: "https://www.ubicloud.com",
  }.freeze

  # Whether any setting that identifies the brand differs from its default.
  def self.custom?
    DEFAULT_BRAND.any? { |key, value| Config.public_send(key) != value }
  end

  # Settings in config.rb whose defaults are names below Ubicloud's domains.
  SERVICE_NAMES = %i[
    postgres_service_hostname
    postgres_service_hostname_v3
    minio_host_name
    victoria_metrics_host_name
    parseable_host_name
    inference_dns_zone
  ].freeze

  # Why the control plane must not start, or nil. With its own brand, it must
  # not give databases and other services names below Ubicloud's domains.
  def self.service_names_error
    return unless custom?

    names = SERVICE_NAMES.select { /(\A|\.)ubicloud\.(com|app)\.?\z/i.match?(Config.public_send(it)) }
    return if names.empty?

    "The brand is not the default, but these settings name services below Ubicloud's domains: " \
      "set #{names.map { it.to_s.upcase }.join(", ")} to names of your own before creating resources, because changing them later renames existing ones"
  end

  def self.favicon_type
    ext = File.extname(Config.favicon_path).downcase
    FAVICON_TYPES.fetch(ext) { Rack::Mime.mime_type(ext) }
  end

  # The palette derived from PRIMARY_COLOR, as a hash of shade to
  # [red, green, blue].
  def self.primary_palette(hex = Config.primary_color)
    rgb = hex.delete_prefix("#").scan(/../).map { it.to_i(16) }
    PRIMARY_SHADES.transform_values do |amount|
      target = amount.positive? ? 255 : 0
      rgb.map { (it + ((target - it) * amount.abs)).round }
    end
  end

  def self.primary_hex(shade)
    "#%02x%02x%02x" % primary_palette.fetch(shade)
  end

  # CSS that replaces the console's default primary colour variables, or
  # nil if PRIMARY_COLOR is not set.
  def self.console_style
    return unless Config.primary_color

    variables = primary_palette.keys.map { "--primary-#{it}:#{primary_hex(it)};" }
    "body{#{variables.join}}"
  end

  # CSS that replaces the admin site's accent and link colours, or nil if
  # PRIMARY_COLOR is not set.
  def self.admin_style
    return unless Config.primary_color

    "body{--accent:#{primary_hex(600)};--link:#{primary_hex(700)}}" \
      "@container style(--theme: dark){body{--link:#{primary_hex(400)}}}"
  end

  def self.email_colors
    return DEFAULT_EMAIL_COLORS unless Config.primary_color

    {primary: primary_hex(600), background: primary_hex(50)}
  end

  # The commit this control plane runs, or nil if it is not known.
  def self.source_code_commit
    commit = Config.git_commit_hash
    commit unless commit.nil? || commit == "unknown"
  end

  # Link to the source code of the commit this control plane runs, or to
  # the repository if the commit is not known.
  def self.source_code_link
    (commit = source_code_commit) ? "#{Config.source_code_url}/tree/#{commit}" : Config.source_code_url
  end

  def self.source_code_label
    (commit = source_code_commit) ? "Source code (#{commit})" : "Source code"
  end

  # Content-Security-Policy sources that allow an inline style element
  # with the given CSS, if any.
  def self.csp_style_sources(css)
    css ? ["'sha256-#{Base64.strict_encode64(OpenSSL::Digest::SHA256.digest(css))}'"] : []
  end
end
