# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Config do
  it "can have float config" do
    described_class.class_eval do
      override :test_float, 0.5, float
    end

    expect(described_class.test_float).to eq(0.5)
  end

  it "has no pages below an empty base URL" do
    described_class.class_eval do
      override :test_page_url, url_below("https://www.example.com/docs", "/page"), string
      override :test_no_page_url, url_below("", "/page"), string
    end

    expect(described_class.test_page_url).to eq("https://www.example.com/docs/page")
    expect(described_class.test_no_page_url).to eq("")
  end

  it "can have nil array config" do
    described_class.class_eval do
      override :test_array, nil, array
    end

    expect(described_class.test_array).to be_nil
  end

  it "uuid accepts valid uuid" do
    id = SecureRandom.uuid
    described_class.class_eval do
      override :test_valid_uuid, id, uuid
    end
    expect(described_class.test_valid_uuid).to eq(id)
  end

  it "uuid accepts nil" do
    described_class.class_eval do
      optional :test_nil_uuid, uuid
    end
    expect(described_class.test_nil_uuid).to be_nil
  end

  it "uuid rejects invalid uuid" do
    expect {
      described_class.class_eval do
        override :test_valid_uuid, "invalid", uuid
      end
    }.to raise_error("invalid uuid invalid")
  end

  it "match? accepts nil and matching values" do
    described_class.class_eval do
      override :test_match, "g1", match?(/\A[0-9a-hj-km-np-tv-z]{2}\z/)
      optional :test_nil_match, match?(/\A[0-9a-hj-km-np-tv-z]{2}\z/)
    end
    expect(described_class.test_match).to eq("g1")
    expect(described_class.test_nil_match).to be_nil
  end

  it "match? rejects non-matching values" do
    ["g", "g1x", "gu", "G1", "o1", "1l"].each do |value|
      expect {
        described_class.class_eval do
          override :test_match, value, match?(/\A[0-9a-hj-km-np-tv-z]{2}\z/)
        end
      }.to raise_error(RuntimeError, /invalid value #{Regexp.escape(value.inspect)}, must match/)
    end
  end

  it "ipv4_addresses_by_uuid groups the addresses by UUID" do
    id1 = SecureRandom.uuid
    id2 = SecureRandom.uuid
    described_class.class_eval do
      override :test_no_addresses, "", ipv4_addresses_by_uuid
      override :test_addresses, "#{id1}=203.0.113.2,#{id2}=198.51.100.1,#{id1.upcase}=203.0.113.1,#{id1}=203.0.113.2", ipv4_addresses_by_uuid
    end
    expect(described_class.test_no_addresses).to eq({})
    expect(described_class.test_addresses).to eq({id1 => ["203.0.113.1", "203.0.113.2"], id2 => ["198.51.100.1"]})
  end

  it "ipv4_addresses_by_uuid rejects values that are not a UUID and an IPv4 address" do
    id = SecureRandom.uuid
    cast = described_class.ipv4_addresses_by_uuid

    ["2001:db8::1", "203.0.113.256", "203.0.113.0/24", "203.0.113", "example.com", " 203.0.113.1", "203.0.113.1\n", ""].each do |address|
      expect { cast.call("#{id}=203.0.113.1,#{id}=#{address}") }.to raise_error(RuntimeError, "invalid IPv4 address #{address.inspect} in #{"#{id}=#{address}".inspect}")
    end
    expect { cast.call(id) }.to raise_error(RuntimeError, "invalid IPv4 address \"\" in #{id.inspect}")
    expect { cast.call("203.0.113.1") }.to raise_error(RuntimeError, /invalid IPv4 address/)
    expect { cast.call("hetzner-fsn1=203.0.113.1") }.to raise_error(RuntimeError, "invalid uuid hetzner-fsn1")
  end

  it "ignores LoadError when .env.rb is not present" do
    main = TOPLEVEL_BINDING.eval("self")
    expect(main).to receive(:require_relative).with("lib/casting_config_helpers")
    expect(main).to receive(:require_relative).with(".env").and_raise(LoadError)
    expect(ENV).to receive(:[]) do |k|
      throw :skip, k
    end
    value = catch(:skip) do
      expect { load(File.expand_path("../config.rb", __dir__)) }.not_to raise_error
    end
    expect(value).to eq "SYNC"
  end
end
