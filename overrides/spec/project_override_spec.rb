# frozen_string_literal: true

# Run with OVERRIDE_DIR set to the overrides directory:
#
#   OVERRIDE_DIR=overrides bundle exec rspec overrides/spec
RSpec.describe Project do
  it "loads the example override from OVERRIDE_DIR" do
    expect(File.realpath(Config.override_dir)).to eq File.realpath(File.join(__dir__, ".."))
    expect(described_class.singleton_class.ancestors.first).to eq described_class::PrependClassMethods
    expect(described_class.overrides_loaded?).to be true
  end
end
