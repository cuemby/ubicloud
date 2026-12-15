# frozen_string_literal: true

require "rack/mime"

# Values derived from the branding settings in Config.
module Branding
  FAVICON_TYPES = {".ico" => "image/x-icon"}.freeze

  def self.favicon_type
    ext = File.extname(Config.favicon_path).downcase
    FAVICON_TYPES.fetch(ext) { Rack::Mime.mime_type(ext) }
  end
end
