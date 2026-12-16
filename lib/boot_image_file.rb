# frozen_string_literal: true

require "yaml"

# Boot image versions that an operator adds in the file BOOT_IMAGES_FILE
# names, without changing Prog::DownloadBootImage::BOOT_IMAGE_SHA256.
module BootImageFile
  ARCHES = %w[x64 arm64].freeze
  # Names and versions become part of object keys and of paths on hosts.
  NAME_REGEXP = /\A[a-z0-9][a-z0-9._-]*\z/
  VERSION_REGEXP = /\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z/
  SHA256_REGEXP = /\A\h{64}\z/

  # A copy of table with the entries of the file at path added. An entry
  # for a version that is already in table must have the same checksum.
  # Returns table itself if path is nil.
  def self.merge(table, path)
    return table unless path

    table.merge(load_file(path)) do |image_name, archs, added_archs|
      archs.merge(added_archs) do |arch, versions, added_versions|
        versions.merge(added_versions) do |version, sha256, added_sha256|
          fail_invalid(path, "#{image_name} #{arch} #{version} is already in the code with a different SHA-256 checksum") unless sha256 == added_sha256
          sha256
        end
      end
    end
  end

  def self.fail_invalid(path, message)
    fail "invalid boot images file #{path}: #{message}"
  end
  private_class_method :fail_invalid

  # Loads and checks a YAML or JSON file that maps image names to
  # architectures to versions to SHA-256 checksums.
  def self.load_file(path)
    error = ->(message) { fail_invalid(path, message) }
    mapping = ->(value, name) do
      error.call("#{name} must be a non-empty mapping") unless value.is_a?(Hash) && !value.empty?
      value
    end

    begin
      content = File.read(path, mode: "r:bom|utf-8")
      stream = YAML.parse_stream(content, filename: path)
      images = YAML.safe_load(content, filename: path)
    rescue SystemCallError, Psych::Exception => ex
      error.call(ex.message)
    end

    error.call("the file must have only one YAML document") if stream.children.length > 1
    stream.grep(Psych::Nodes::Mapping).each do |node|
      keys = node.children.each_slice(2).map(&:first).grep(Psych::Nodes::Scalar).map(&:value)
      error.call("merge keys (<<) are not supported") if keys.include?("<<")
      repeated = keys.tally.find { |_, count| count > 1 }
      error.call("the key #{repeated.first.inspect} is repeated") if repeated
    end

    mapping.call(images, "the file").each do |image_name, archs|
      error.call("invalid image name #{image_name.inspect}") unless image_name.is_a?(String) && NAME_REGEXP.match?(image_name)

      mapping.call(archs, image_name).each do |arch, versions|
        error.call("#{image_name} has an unknown architecture #{arch.inspect}, must be one of: #{ARCHES.join(", ")}") unless ARCHES.include?(arch)

        mapping.call(versions, "#{image_name} #{arch}").each do |version, sha256|
          error.call("#{image_name} #{arch} has an invalid version #{version.inspect}, must be a quoted string") unless version.is_a?(String) && VERSION_REGEXP.match?(version)
          error.call("#{image_name} #{arch} #{version} has an invalid SHA-256 checksum, must be a quoted string of 64 hexadecimal digits") unless sha256.is_a?(String) && SHA256_REGEXP.match?(sha256)
        end

        # Hosts compare the checksum with the lower case output of openssl.
        versions.transform_values!(&:downcase)
      end
    end
  end
end
