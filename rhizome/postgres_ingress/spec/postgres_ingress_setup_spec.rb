# frozen_string_literal: true

require_relative "../lib/postgres_ingress_setup"

RSpec.describe PostgresIngressSetup do
  subject(:setup) { described_class.new }

  let(:commands) { [] }

  before { allow(setup).to receive(:_run_command) { |*command, **| commands << command.join(" ") } }

  describe "#install" do
    let(:url) { "https://example.com/postgres-ingress" }

    it "replaces the binary and restarts the service if it is running" do
      expect(setup).to receive(:curl_file).with(url, "/usr/local/bin/postgres-ingress.new").and_return("digest")
      expect(File).to receive(:rename).with("/usr/local/bin/postgres-ingress.new", "/usr/local/bin/postgres-ingress")
      expect(FileUtils).to receive(:mkdir_p).with("/etc/postgres-ingress")
      expect(setup).to receive(:safe_write_to_file).with("/etc/systemd/system/postgres-ingress.service", described_class::SERVICE)

      setup.install(url, "digest")

      expect(commands).to eq [
        "chmod 0755 /usr/local/bin/postgres-ingress.new",
        "systemctl daemon-reload",
        "systemctl try-restart postgres-ingress",
      ]
    end

    it "keeps the binary if the download does not match the digest" do
      expect(setup).to receive(:curl_file).and_return("other")
      expect(File).not_to receive(:rename)
      expect { setup.install(url, "digest") }.to raise_error RuntimeError, "Invalid SHA-256 digest"
      expect(commands).to be_empty
    end
  end

  describe "#configure" do
    it "checks the configuration before it is used" do
      expect(setup).to receive(:safe_write_to_file).with("/etc/postgres-ingress/config.json.new", "{}").ordered
      expect(File).to receive(:rename).with("/etc/postgres-ingress/config.json.new", "/etc/postgres-ingress/config.json").ordered do
        expect(commands).to eq ["/usr/local/bin/postgres-ingress -check -config /etc/postgres-ingress/config.json.new"]
      end

      setup.configure("{}")

      expect(commands.drop(1)).to eq ["systemctl enable postgres-ingress", "systemctl reload-or-restart postgres-ingress"]
    end

    it "keeps the old configuration if the new one is invalid" do
      expect(setup).to receive(:safe_write_to_file)
      expect(setup).to receive(:_run_command).with("/usr/local/bin/postgres-ingress", any_args).and_raise(CommandFail.new("failed", "", ""))
      expect(File).not_to receive(:rename)
      expect { setup.configure("{}") }.to raise_error CommandFail
    end
  end
end
