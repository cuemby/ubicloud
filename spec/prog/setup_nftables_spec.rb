# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::SetupNftables do
  subject(:sn) {
    described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}], prog: "SetupNftables"))
  }

  let(:vmh) { Prog::Vm::HostNexus.assemble("1.1.1.1").subject }

  describe "#start" do
    it "Sets it up and pops" do
      Address.create(cidr: "2001:db8::/64", routed_to_host_id: vmh.id)
      Address.create(cidr: "123.123.123.0/24", routed_to_host_id: vmh.id)

      expect(sn.sshable).to receive(:_cmd).with("sudo host/bin/setup-nftables.rb \\[\\\"123.123.123.0/24\\\"\\] \\[\\\"1.1.1.1\\\"\\]")

      expect { sn.start }.to exit({"msg" => "nftables was setup"})
    end

    # An address the host claims, such as its main IP, is one no VM can take,
    # so nothing would ever add it to the allowed set and a block would strand
    # it. The claim is its assigned_host_address row.
    it "never blocks an address the host claims" do
      claimed = Address.create(cidr: "23.105.176.1/32", routed_to_host_id: vmh.id)
      AssignedHostAddress.create(host_id: vmh.id, ip: "23.105.176.1", address_id: claimed.id)
      Address.create(cidr: "123.123.123.0/24", routed_to_host_id: vmh.id)

      expect(sn.sshable).to receive(:_cmd).with("sudo host/bin/setup-nftables.rb \\[\\\"123.123.123.0/24\\\"\\] \\[\\\"1.1.1.1\\\",\\\"23.105.176.1\\\"\\]")

      expect { sn.start }.to exit({"msg" => "nftables was setup"})
    end

    it "allows a host ip inside a blocked subnet" do
      vmh = Prog::Vm::HostNexus.assemble("146.94.217.2", ipv4_subnets: ["146.94.217.0/28"]).subject
      sn = described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}], prog: "SetupNftables"))

      expect(sn.sshable).to receive(:_cmd).with("sudo host/bin/setup-nftables.rb \\[\\\"146.94.217.0/28\\\"\\] \\[\\\"146.94.217.2\\\"\\]")

      expect { sn.start }.to exit({"msg" => "nftables was setup"})
    end

    context "when asked to share the host's IPv4 address" do
      subject(:sn) {
        described_class.new(Strand.new(stack: [{"subject_id" => vmh.id, "enable_shared_ipv4" => true}], prog: "SetupNftables"))
      }

      it "marks the host as sharing only after the host has the rules" do
        expect(sn.sshable).to receive(:_cmd) do |command|
          expect(JSON.parse(command.shellsplit.last)).to eq("address" => "1.1.1.1", "max_connections_per_vm" => 2048, "port_forwards" => [])
          expect(vmh.reload.shared_ipv4_enabled).to be false
        end

        expect { sn.start }.to exit({"msg" => "nftables was setup"})
        expect(vmh.reload.shared_ipv4_enabled).to be true
      end

      it "does not mark the host as sharing if installing the rules fails" do
        expect(sn.sshable).to receive(:_cmd).and_raise(Sshable::SshError.new("setup-nftables.rb", "", "bad rules", 1, nil))

        expect { sn.start }.to raise_error(Sshable::SshError)
        expect(vmh.reload.shared_ipv4_enabled).to be false
      end
    end

    context "when the host shares its IPv4 address" do
      def shared_ipv4_config
        config = nil
        expect(sn.sshable).to receive(:_cmd) do |command|
          *args, config = command.shellsplit
          expect(args).to eq ["sudo", "host/bin/setup-nftables.rb", "[]", sn.vm_host.assigned_host_addresses_dataset.select_order_map(:ip).map { it.network.to_s }.to_json]
        end
        expect { sn.start }.to exit({"msg" => "nftables was setup"})
        JSON.parse(config)
      end

      before { vmh.update(shared_ipv4_enabled: true) }

      it "passes the address and no port forwards by default" do
        expect(shared_ipv4_config).to eq("address" => "1.1.1.1", "max_connections_per_vm" => 2048, "port_forwards" => [])
      end

      it "passes the port forwards with the link addresses of the VMs" do
        vm = create_vm(vm_host_id: vmh.id, local_vetho_ip: "169.254.0.10")
        vmh.add_port_forward(vm:, protocol: "udp", host_port: 53)
        vmh.add_port_forward(vm:, protocol: "tcp", host_port: 5432)

        expect(shared_ipv4_config["port_forwards"]).to eq [
          {"protocol" => "tcp", "host_port" => 5432, "vm_address" => "169.254.0.11"},
          {"protocol" => "udp", "host_port" => 53, "vm_address" => "169.254.0.11"},
        ]
      end
    end
  end
end
