# frozen_string_literal: true

require "base64"
require "resolv"

# Adapted from https://github.com/interagent/pliny/blob/fcc8f3b103ec5296bd754898fdefeb2fda2ab292/lib/pliny/config_helpers.rb
#
# It is MIT licensed.
module CastingConfigHelpers
  def assign_cast_clear(name, method, clear)
    env_name = name.to_s.upcase
    uncast_value = yield env_name
    create(name, cast(uncast_value, method))
    ENV.delete(env_name) if clear
  end

  def mandatory(name, method, clear: false)
    assign_cast_clear name, method, clear do |env_name|
      ENV.fetch(env_name)
    end
  end

  def optional(name, method, clear: false)
    assign_cast_clear name, method, clear do |env_name|
      ENV[env_name]
    end
  end

  def override(name, default, method, clear: false)
    assign_cast_clear name, method, clear do |env_name|
      ENV[env_name] || default
    end
  end

  def int
    ->(v) { v.to_i }
  end

  def float
    ->(v) { v.to_f }
  end

  def bool
    ->(v) { v.to_s == "true" }
  end

  def string
    nil
  end

  def uuid
    ->(v) do
      if v.nil? || /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/.match?(v)
        v
      else
        raise "invalid uuid #{v}"
      end
    end
  end

  def match?(regexp)
    ->(v) do
      if v.nil? || regexp.match?(v)
        v
      else
        raise "invalid value #{v.inspect}, must match #{regexp}"
      end
    end
  end

  def base64
    ->(v) { v && Base64.decode64(v) }
  end

  def symbol
    ->(v) { v.to_sym }
  end

  # optional :accronyms, array(string)
  # => ['a', 'b']
  # optional :numbers, array(int)
  # => [1, 2]
  # optional :notype, array
  # => ['a', 'b']
  def array(method = nil)
    ->(v) do
      v&.split(",")&.map { |a| cast(a, method) }
    end
  end

  # Comma separated pairs of a UUID and an IPv4 address. A UUID can have more
  # than one address.
  # override :addresses, "", ipv4_addresses_by_uuid
  # => {"caa7a807-36c5-8420-a75c-f906839dad71" => ["203.0.113.1", "203.0.113.2"]}
  def ipv4_addresses_by_uuid
    ->(v) do
      pairs = v.split(",").map do |pair|
        id, _, address = pair.partition("=")
        raise "invalid IPv4 address #{address.inspect} in #{pair.inspect}" unless Resolv::IPv4::Regex.match?(address)
        [cast(id.downcase, uuid), address]
      end
      pairs.group_by(&:first).transform_values { |group| group.map(&:last).uniq.sort }
    end
  end

  private

  # The address of a page below a base URL. An empty base URL means that
  # there is no such site, so the page doesn't exist either.
  def url_below(base, path)
    base.empty? ? "" : "#{base}#{path}"
  end

  def cast(value, method)
    method ? method.call(value) : value
  end

  def create(name, value)
    instance_variable_set(:"@#{name}", value)
    instance_eval "def #{name}; @#{name} end", __FILE__, __LINE__
    if value.is_a?(TrueClass) || value.is_a?(FalseClass)
      instance_eval "def #{name}?; !!@#{name} end", __FILE__, __LINE__
    end
  end
end
