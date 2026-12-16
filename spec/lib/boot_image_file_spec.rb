# frozen_string_literal: true

require "open3"
require "tmpdir"
require_relative "../model/spec_helper"

RSpec.describe BootImageFile do
  let(:sha) { "0123456789abcdef" * 4 }
  let(:other_sha) { "f" * 64 }

  def with_file(content)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "boot_images.yml")
      File.write(path, content)
      yield path
    end
  end

  describe ".merge" do
    let(:table) {
      {
        "postgres-ubuntu-2604" => {"x64" => {"20260101.1.0" => other_sha}.freeze}.freeze,
        "ubuntu-noble" => {"x64" => {"20260101" => other_sha}.freeze}.freeze,
      }.freeze
    }

    it "returns the table itself without a file" do
      expect(described_class.merge(table, nil)).to equal table
    end

    it "adds images, architectures and versions, and leaves the table alone" do
      added = {
        "postgres-ubuntu-2604" => {"x64" => {"20260201.1.0" => sha}, "arm64" => {"20260201.1.0" => sha}},
        "debian-13" => {"x64" => {"20260201-1" => sha}},
      }
      with_file(added.to_json) do |path|
        expect(described_class.merge(table, path)).to eq(
          "postgres-ubuntu-2604" => {"x64" => {"20260101.1.0" => other_sha, "20260201.1.0" => sha}, "arm64" => {"20260201.1.0" => sha}},
          "ubuntu-noble" => {"x64" => {"20260101" => other_sha}},
          "debian-13" => {"x64" => {"20260201-1" => sha}},
        )
      end
      expect(table["postgres-ubuntu-2604"]).to eq("x64" => {"20260101.1.0" => other_sha})
    end

    it "replaces the checksum of a version already in the table" do
      with_file({"ubuntu-noble" => {"x64" => {"20260101" => sha}}}.to_json) do |path|
        expect(described_class.merge(table, path).dig("ubuntu-noble", "x64")).to eq("20260101" => sha)
      end
    end

    it "adds the file BOOT_IMAGES_FILE names to the table of DownloadBootImage" do
      with_file({"postgres-ubuntu-2604" => {"x64" => {"99990101.1.0" => sha}}}.to_json) do |path|
        # The table is built when the class is loaded, so load it in a new process.
        env = {"BOOT_IMAGES_FILE" => path, "FORCE_AUTOLOAD" => nil, "CLOVER_FREEZE" => nil}
        code = 'puts Prog::DownloadBootImage::BOOT_IMAGE_SHA256.dig("postgres-ubuntu-2604", "x64").max.join(" ")'
        output, status = Open3.capture2(env, Gem.ruby, "-r", "./loader", "-e", code)
        expect(status).to be_success
        expect(output).to eq "99990101.1.0 #{sha}\n"
      end
    end
  end

  describe ".load_file" do
    it "loads YAML, and returns checksums in lower case" do
      with_file("ubuntu-noble:\n  x64:\n    \"20260201\": \"#{sha.upcase}\"\n") do |path|
        expect(described_class.load_file(path)).to eq("ubuntu-noble" => {"x64" => {"20260201" => sha}})
      end
    end

    sha = "a" * 64
    {
      "" => "the file must be a non-empty mapping",
      "- a\n" => "the file must be a non-empty mapping",
      "{}\n" => "the file must be a non-empty mapping",
      "1: {}\n" => "invalid image name 1",
      "../a: {}\n" => "invalid image name \"../a\"",
      "a: x\n" => "a must be a non-empty mapping",
      "a: {}\n" => "a must be a non-empty mapping",
      "a: {amd64: {}}\n" => "a has an unknown architecture \"amd64\", must be one of: x64, arm64",
      "a: {x64: {}}\n" => "a x64 must be a non-empty mapping",
      "a: {x64: {20260201: \"#{sha}\"}}\n" => "a x64 has an invalid version 20260201, must be a quoted string",
      "a: {x64: {\"1/2\": \"#{sha}\"}}\n" => "a x64 has an invalid version \"1/2\", must be a quoted string",
      "a: {x64: {\"1\": 5}}\n" => "a x64 1 has an invalid SHA-256 checksum, must be a quoted string of 64 hexadecimal digits",
      "a: {x64: {\"1\": \"#{sha}a\"}}\n" => "a x64 1 has an invalid SHA-256 checksum, must be a quoted string of 64 hexadecimal digits",
      "a: {x64: {\"1\": \"#{"g" * 64}\"}}\n" => "a x64 1 has an invalid SHA-256 checksum, must be a quoted string of 64 hexadecimal digits",
    }.each do |yaml, message|
      it "rejects #{yaml.inspect}" do
        with_file(yaml) do |path|
          expect { described_class.load_file(path) }.to raise_error(RuntimeError, "invalid boot images file #{path}: #{message}")
        end
      end
    end

    it "names the file if it is not valid YAML or does not exist" do
      with_file("a: [") do |path|
        expect { described_class.load_file(path) }.to raise_error(RuntimeError, /\Ainvalid boot images file #{Regexp.escape(path)}: /)
      end
      expect { described_class.load_file("/nonexistent.yml") }.to raise_error(RuntimeError, /\Ainvalid boot images file \/nonexistent\.yml: No such file/)
    end
  end
end
