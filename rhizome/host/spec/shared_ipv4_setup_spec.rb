# frozen_string_literal: true

require_relative "../lib/shared_ipv4_setup"

RSpec.describe SharedIpv4Setup do
  subject(:setup) { described_class.new }

  let(:path) { described_class::NFTABLES_PATH }
  let(:config) { {"address" => "203.0.113.10", "max_connections_per_vm" => 2048, "port_forwards" => []} }

  describe ".enabled?" do
    it "tells whether the file with the rules is there" do
      expect(File).to receive(:exist?).with(path).and_return(true, false)
      expect(described_class.enabled?).to be true
      expect(described_class.enabled?).to be false
    end
  end

  describe "#install" do
    it "checks the rules before it writes and loads them" do
      ruleset = setup.generate_ruleset(config)
      expect(setup).to receive(:_run_command).with("nft", "--check", "--file", "-", stdin: ruleset).ordered
      expect(setup).to receive(:safe_write_to_file).with(path, ruleset).ordered
      expect(setup).to receive(:_run_command).with("systemctl reload nftables").ordered
      setup.install(config)
    end

    it "keeps the current file if the rules are bad" do
      expect(setup).to receive(:_run_command).with("nft", "--check", "--file", "-", stdin: String).and_raise(CommandFail.new("", "", ""))
      expect(setup).not_to receive(:safe_write_to_file)
      expect { setup.install(config) }.to raise_error(CommandFail)
    end
  end

  describe "#uninstall" do
    it "removes the rules" do
      expect(described_class).to receive(:enabled?).and_return(true)
      expect(setup).to receive(:rm_if_exists).with(path)
      expect(setup).to receive(:_run_command).with("systemctl reload nftables")
      setup.uninstall
    end

    it "does nothing if the rules aren't there" do
      expect(described_class).to receive(:enabled?).and_return(false)
      expect(setup).not_to receive(:_run_command)
      setup.uninstall
    end
  end

  describe "#generate_ruleset" do
    it "forwards no ports by default" do
      expect(setup.generate_ruleset(config)).to eq(<<~NFTABLES_CONF)
        #!/usr/sbin/nft -f
        table ip shared_ipv4;
        delete table ip shared_ipv4;
        table ip shared_ipv4 {
          set connections_per_vm {
            type ipv4_addr;
            size 65536;
            flags dynamic;
          }

          chain prerouting {
            type nat hook prerouting priority dstnat; policy accept;
          }

          chain forward {
            type filter hook forward priority filter; policy accept;
            # All VMs share the reputation of one address, so don't send mail from it
            ip saddr 169.254.0.0/16 tcp dport 25 ct state new counter drop
            # Keep a VM from using up the ports of the address
            ip saddr 169.254.0.0/16 ct state new add @connections_per_vm { ip saddr ct count over 2048 } counter drop
            # Only a forwarded port can open a connection to a VM
            ip daddr 169.254.0.0/16 ct state established,related accept
            ip daddr 169.254.0.0/16 ct status dnat accept
            ip daddr 169.254.0.0/16 counter drop
          }

          chain postrouting {
            type nat hook postrouting priority srcnat; policy accept;
            ip saddr 169.254.0.0/16 snat to 203.0.113.10
          }
        }
      NFTABLES_CONF
    end

    it "forwards the given ports" do
      config["port_forwards"] = [
        {"protocol" => "tcp", "host_port" => 5432, "vm_address" => "169.254.0.11", "vm_port" => 5433},
        {"protocol" => "udp", "host_port" => 53, "vm_address" => "169.254.0.13", "vm_port" => 53},
      ]
      expect(setup.generate_ruleset(config)).to include(<<-PREROUTING)
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    ip daddr 203.0.113.10 tcp dport 5432 dnat to 169.254.0.11:5433
    ip daddr 203.0.113.10 udp dport 53 dnat to 169.254.0.13:53
  }
      PREROUTING
    end
  end
end
