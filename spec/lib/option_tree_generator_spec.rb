# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe OptionTreeGenerator do
  it "offers nothing for an option whose parent has no values" do
    options = described_class.new
    options.add_option(name: "location", values: [])
    options.add_option(name: "size", values: ["small"], parent: "location")
    option_tree, parents = options.serialize

    expect(described_class.generate_allowed_options("location", option_tree, parents)).to eq([])
    expect(described_class.generate_allowed_options("size", option_tree, parents)).to eq([])
  end
end
