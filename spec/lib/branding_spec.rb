# frozen_string_literal: true

RSpec.describe Branding do
  describe ".custom?" do
    it "is false with the default brand settings" do
      expect(described_class.custom?).to be false
    end

    [
      [:product_name, "Example Cloud"],
      [:support_email, "support@example.com"],
      [:website_url, "https://www.example.com"],
    ].each do |key, value|
      it "is true when #{key} is not the default" do
        allow(Config).to receive(key).and_return(value)
        expect(described_class.custom?).to be true
      end
    end
  end

  describe ".service_names_error" do
    it "is nil with the default brand settings" do
      expect(described_class.service_names_error).to be_nil
    end

    it "names the settings that are left at Ubicloud's names in a control plane with its own brand" do
      allow(Config).to receive_messages(product_name: "Example Cloud", minio_host_name: "minio.example.com", inference_dns_zone: "notubicloud.com")
      expect(described_class.service_names_error).to end_with(
        "set POSTGRES_SERVICE_HOSTNAME, POSTGRES_SERVICE_HOSTNAME_V3, VICTORIA_METRICS_HOST_NAME, PARSEABLE_HOST_NAME to names of your own before creating resources, because changing them later renames existing ones",
      )
    end

    it "is nil when the brand sets every name" do
      allow(Config).to receive_messages(product_name: "Example Cloud", **described_class::SERVICE_NAMES.to_h { [it, "#{it}.example.com"] })
      expect(described_class.service_names_error).to be_nil
    end
  end

  describe ".favicon_type" do
    it "is image/x-icon for an .ico file" do
      expect(described_class.favicon_type).to eq("image/x-icon")
    end

    it "follows the file extension for other files" do
      allow(Config).to receive(:favicon_path).and_return("/brand/favicon.PNG")
      expect(described_class.favicon_type).to eq("image/png")
    end
  end

  describe ".primary_palette" do
    it "uses the colour as shade 600 and blends the other shades towards white and black" do
      palette = described_class.primary_palette("#2563eb")
      expect(palette.keys).to eq([50, 100, 200, 300, 400, 500, 600, 700, 800, 900, 950])
      expect(palette[600]).to eq([37, 99, 235])
      expect(palette[50]).to eq([244, 247, 254])
      expect(palette[950]).to eq([13, 35, 82])
    end
  end

  context "without PRIMARY_COLOR" do
    it "keeps the default styles and colours" do
      expect(described_class.console_style).to be_nil
      expect(described_class.admin_style).to be_nil
      expect(described_class.email_colors).to eq(primary: "#ea580c", background: "#fef4ea")
      expect(described_class.csp_style_sources(described_class.console_style)).to eq([])
    end
  end

  context "with PRIMARY_COLOR" do
    before do
      allow(Config).to receive(:primary_color).and_return("#2563eb")
    end

    it "replaces the console's primary colour variables" do
      expect(described_class.console_style).to start_with("body{--primary-50:#f4f7fe;")
      expect(described_class.console_style).to include("--primary-600:#2563eb;")
    end

    it "replaces the admin site's accent and link colours" do
      expect(described_class.admin_style).to eq("body{--accent:#2563eb;--link:#1f54c8}@container style(--theme: dark){body{--link:#719af2}}")
    end

    it "derives the email colours" do
      expect(described_class.email_colors).to eq(primary: "#2563eb", background: "#f4f7fe")
    end

    it "returns the CSP hash source of the inline style" do
      # printf '%s' 'body{--primary-600:#2563eb;}' | openssl dgst -sha256 -binary | base64
      expect(described_class.csp_style_sources("body{--primary-600:#2563eb;}")).to eq(["'sha256-S+W9m9XlCo0l7w/UMf2DzJ78imnesBM0iSQ5UU3JAAk='"])
    end
  end

  describe "source code link" do
    before do
      allow(Config).to receive(:source_code_url).and_return("https://git.example.com/cloud")
    end

    it "points at the running commit when it is known" do
      allow(Config).to receive(:git_commit_hash).and_return("abc12345")
      expect(described_class.source_code_commit).to eq("abc12345")
      expect(described_class.source_code_link).to eq("https://git.example.com/cloud/tree/abc12345")
      expect(described_class.source_code_label).to eq("Source code (abc12345)")
    end

    it "points at the repository when the commit is not known" do
      [nil, "unknown"].each do |commit|
        allow(Config).to receive(:git_commit_hash).and_return(commit)
        expect(described_class.source_code_commit).to be_nil
        expect(described_class.source_code_link).to eq("https://git.example.com/cloud")
        expect(described_class.source_code_label).to eq("Source code")
      end
    end
  end
end
