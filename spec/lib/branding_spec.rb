# frozen_string_literal: true

RSpec.describe Branding do
  describe ".favicon_type" do
    it "is image/x-icon for an .ico file" do
      expect(described_class.favicon_type).to eq("image/x-icon")
    end

    it "follows the file extension for other files" do
      allow(Config).to receive(:favicon_path).and_return("/brand/favicon.PNG")
      expect(described_class.favicon_type).to eq("image/png")
    end
  end
end
