# frozen_string_literal: true

RSpec.describe Prog::Vnet::Metal::UpdateFirewallRules do
  subject(:nx) {
    described_class.new(@st)
  }

  let(:project) { Project.create(name: "test-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:vmh) { create_vm_host }
  let(:ps) {
    PrivateSubnet.create(
      name: "ps", location_id:,
      net6: "fd10:9b0b:6b4b:8fbb::/64",
      net4: "10.0.0.0/26",
      state: "waiting",
      project:,
    )
  }
  let(:firewall) {
    Firewall.create(name: "test-fw", location_id:, project:).tap do |fw|
      fw.add_private_subnet(ps)
    end
  }
  let(:nic) {
    Nic.create(
      private_subnet_id: ps.id,
      private_ipv6: NetAddr::IPv6Net.parse("fd00::1/128"),
      private_ipv4: NetAddr::IPv4Net.parse("10.0.0.1/32"),
      mac: "00:00:00:00:00:01",
      name: "nic0",
      state: "active",
    )
  }
  let(:vm) {
    firewall
    Vm.create(
      vm_host: vmh,
      name: "test-vm",
      family: "standard",
      cores: 1,
      vcpus: 2,
      cpu_percent_limit: 200,
      cpu_burst_percent_limit: 0,
      memory_gib: 4,
      arch: "x64",
      boot_image: "ubuntu-jammy",
      location_id:,
      project_id: project.id,
      display_state: "running",
      ip4_enabled: false,
      unix_user: "ubi",
      public_key: "ssh-ed25519 test",
      ephemeral_net6: NetAddr::IPv6Net.parse("fd00::1/79"),
    ).tap do |v|
      nic.update(vm_id: v.id)
    end
  }
  let(:sshable) { nx.vm.vm_host.sshable }

  before do
    @st = Strand.create_with_id(vm, prog: "Vnet::Metal::UpdateFirewallRules", label: "update_firewall_rules")
  end

  describe "#before_run" do
    it "pops if vm is to be destroyed" do
      vm.incr_destroy
      expect { nx.before_run }.to exit({"msg" => "firewall rule is added"})
    end

    it "pops if vm is to be started after a host reboot" do
      vm.incr_start_after_host_reboot
      expect { nx.before_run }.to exit({"msg" => "vm is to be started after host reboot"})
    end

    it "does not pop if vm is not to be destroyed" do
      expect { nx.before_run }.not_to exit
    end
  end

  describe "update_firewall_rules" do
    def create_firewall_rules
      firewall.replace_firewall_rules([
        {cidr: "1.1.1.1/32", port_range: Sequel.pg_range(22..22)},
        {cidr: "10.10.10.0/26", port_range: Sequel.pg_range(80..9999)},
        {cidr: "123.123.123.64/27", port_range: Sequel.pg_range(8080..11999)},
        {cidr: "123.123.123.64/26", port_range: Sequel.pg_range(9000..15999)},
        {cidr: "fd00::1/128", port_range: Sequel.pg_range(8080..65535)},
        {cidr: "fd00::1/64", port_range: Sequel.pg_range(0..8080)},
        {cidr: "fd00::2/64", port_range: Sequel.pg_range(80..9999)},
      ])
    end

    it "populates elements if there are fw rules" do
      GloballyBlockedDnsname.create(dns_name: "blockedhost.com", ip_list: ["123.123.123.123", "2a00:1450:400e:811::200e"])
      create_firewall_rules

      expect(sshable).to receive(:_cmd).with("sudo ip netns exec #{vm.inhost_name} nft --file -", stdin: <<ADD_RULES, log: :on_error)
# An nftables idiom for idempotent re-create of a named entity: merge
# in an empty table (a no-op if the table already exists) and then
# delete, before creating with a new definition.
table inet fw_table;
delete table inet fw_table;
table inet fw_table {
  set allowed_ipv4_tcp_port_tuple {
    type ipv4_addr . inet_service;
    flags interval;
elements = {1.1.1.1/32 . 22,10.10.10.0/26 . 80-9999,123.123.123.64/26 . 9000-15999,123.123.123.64/27 . 8080-8999}
  }

  set allowed_ipv4_udp_port_tuple {
    type ipv4_addr . inet_service;
    flags interval;

  }

  set allowed_ipv4_lb_dest_set {
    type ipv4_addr . inet_service;
    flags interval;

  }

  set allowed_ipv6_tcp_port_tuple {
    type ipv6_addr . inet_service;
    flags interval;
elements = {fd00::/64 . 0-9999,fd00::1/128 . 10000-65535}
  }

  set allowed_ipv6_udp_port_tuple {
    type ipv6_addr . inet_service;
    flags interval;

  }

  set allowed_ipv6_lb_dest_set {
    type ipv6_addr . inet_service;
    flags interval;

  }

  set private_ipv4_cidrs {
    type ipv4_addr;
    flags interval;
    elements = {
      10.0.0.1/32
    }
  }

  set private_ipv6_cidrs {
    type ipv6_addr
    flags interval
    elements = { fd00::1/128 }
  }

  set globally_blocked_ipv4s {
    type ipv4_addr;
    flags interval;
elements = {123.123.123.123/32}
  }

  set globally_blocked_ipv6s {
    type ipv6_addr;
    flags interval;
elements = {2a00:1450:400e:811::200e/128}
  }

  chain forward_ingress {
    type filter hook forward priority filter; policy drop;

    # Destination port 111 is reserved for the portmapper. We block it to
    # prevent abuse.
    meta l4proto { tcp, udp } th dport 111 drop

    # Drop all traffic from globally blocked IPs. This is mainly used to
    # block access to malicious IPs that are known to cause issues on the
    # internet.
    ip saddr @globally_blocked_ipv4s drop
    ip6 saddr @globally_blocked_ipv6s drop
    ip daddr @globally_blocked_ipv4s drop
    ip6 daddr @globally_blocked_ipv6s drop

    # If we are using @private_ipv4_cidrs as source address, we allow all
    # established,related,new traffic because this is outgoing traffic.
    ip saddr @private_ipv4_cidrs ct state established,related,new counter accept

    # If we are using clover_ephemeral, that means we are using ipsec. We need
    # to allow traffic for the private communication and block via firewall
    # rules through @allowed_ipv4_tcp/udp_port_tuple and @allowed_ipv6_tcp/udp_port_tuple
    # in the next section of rules.
    ip6 daddr fd00::1:0:0:0/80 counter accept
    ip6 saddr fd00::1:0:0:0/80 counter accept

    # Allow TCP and UDP traffic into the VM using any address, such as;
    #  - public ipv4
    #  - private ipv4
    #  - public ipv6 (guest_ephemeral)
    #  - private ipv6
    #  - private clover ephemeral ipv6
    ip saddr . tcp dport @allowed_ipv4_tcp_port_tuple ct state established,related,new counter accept
    ip saddr . udp dport @allowed_ipv4_udp_port_tuple ct state established,related,new counter accept
    ip6 saddr . tcp dport @allowed_ipv6_tcp_port_tuple ct state established,related,new counter accept
    ip6 saddr . udp dport @allowed_ipv6_udp_port_tuple ct state established,related,new counter accept

    # Allow outgoing traffic from the VM using the following addresses as
    # source address.
    ip6 saddr @private_ipv6_cidrs ct state established,related,new counter accept
    ip6 saddr fd00::/80 ct state established,related,new counter accept

    # Allow incoming traffic to the VM using the following addresses as
    # destination address. This is needed to allow the return traffic.
    ip6 daddr @private_ipv6_cidrs ct state established,related counter accept
    ip6 daddr fd00::/80 ct state established,related counter accept
    ip daddr @private_ipv4_cidrs ct state established,related counter accept

    # Allow ping for all
    ip saddr 0.0.0.0/0 icmp type echo-request counter accept
    ip daddr 0.0.0.0/0 icmp type echo-request counter accept
    ip saddr 0.0.0.0/0 icmp type echo-reply counter accept
    ip daddr 0.0.0.0/0 icmp type echo-reply counter accept
    ip6 saddr ::/0 icmpv6 type echo-request counter accept
    ip6 daddr ::/0 icmpv6 type echo-request counter accept
    ip6 saddr ::/0 icmpv6 type echo-reply counter accept
    ip6 daddr ::/0 icmpv6 type echo-reply counter accept

    # Allow load balancer traffic

  }
}
ADD_RULES

      expect { nx.update_firewall_rules }.to exit({"msg" => "firewall rule is added"})
    end

    it "populates load balancer destination sets and adds related rules" do
      GloballyBlockedDnsname.create(dns_name: "blockedhost.com", ip_list: ["123.123.123.123", "2a00:1450:400e:811::200e"])
      create_firewall_rules

      lb = LoadBalancer.create(
        name: "test-lb",
        health_check_protocol: "http",
        health_check_endpoint: "/health",
        project_id: project.id,
        private_subnet_id: ps.id,
      )
      LoadBalancerPort.create(load_balancer_id: lb.id, src_port: 443, dst_port: 8443)

      nic2 = Nic.create(
        private_subnet_id: ps.id,
        private_ipv6: NetAddr::IPv6Net.parse("fd00::/124"),
        private_ipv4: NetAddr::IPv4Net.parse("10.0.0.2/32"),
        mac: "00:00:00:00:00:02",
        name: "nic2",
        state: "active",
      )
      vm2 = Vm.create(
        vm_host: vmh,
        name: "test-vm2",
        family: "standard",
        cores: 1,
        vcpus: 2,
        cpu_percent_limit: 200,
        cpu_burst_percent_limit: 0,
        memory_gib: 4,
        arch: "x64",
        boot_image: "ubuntu-jammy",
        location_id:,
        project_id: project.id,
        display_state: "running",
        ip4_enabled: false,
        unix_user: "ubi",
        public_key: "ssh-ed25519 test",
        ephemeral_net6: NetAddr::IPv6Net.parse("fd01::/79"),
      )
      nic2.update(vm_id: vm2.id)

      LoadBalancerVm.create(load_balancer_id: lb.id, vm_id: vm.id)
      LoadBalancerVm.create(load_balancer_id: lb.id, vm_id: vm2.id)

      expect(sshable).to receive(:_cmd).with("sudo ip netns exec #{vm.inhost_name} nft --file -", stdin: <<ADD_RULES, log: :on_error)
# An nftables idiom for idempotent re-create of a named entity: merge
# in an empty table (a no-op if the table already exists) and then
# delete, before creating with a new definition.
table inet fw_table;
delete table inet fw_table;
table inet fw_table {
  set allowed_ipv4_tcp_port_tuple {
    type ipv4_addr . inet_service;
    flags interval;
elements = {1.1.1.1/32 . 22,10.10.10.0/26 . 80-9999,123.123.123.64/26 . 9000-15999,123.123.123.64/27 . 8080-8999}
  }

  set allowed_ipv4_udp_port_tuple {
    type ipv4_addr . inet_service;
    flags interval;

  }

  set allowed_ipv4_lb_dest_set {
    type ipv4_addr . inet_service;
    flags interval;
elements = {10.10.10.0/26 . 8443}
  }

  set allowed_ipv6_tcp_port_tuple {
    type ipv6_addr . inet_service;
    flags interval;
elements = {fd00::/64 . 0-9999,fd00::1/128 . 10000-65535}
  }

  set allowed_ipv6_udp_port_tuple {
    type ipv6_addr . inet_service;
    flags interval;

  }

  set allowed_ipv6_lb_dest_set {
    type ipv6_addr . inet_service;
    flags interval;
elements = {fd00::/64 . 8443}
  }

  set private_ipv4_cidrs {
    type ipv4_addr;
    flags interval;
    elements = {
      10.0.0.1/32
    }
  }

  set private_ipv6_cidrs {
    type ipv6_addr
    flags interval
    elements = { fd00::1/128 }
  }

  set globally_blocked_ipv4s {
    type ipv4_addr;
    flags interval;
elements = {123.123.123.123/32}
  }

  set globally_blocked_ipv6s {
    type ipv6_addr;
    flags interval;
elements = {2a00:1450:400e:811::200e/128}
  }

  chain forward_ingress {
    type filter hook forward priority filter; policy drop;

    # Destination port 111 is reserved for the portmapper. We block it to
    # prevent abuse.
    meta l4proto { tcp, udp } th dport 111 drop

    # Drop all traffic from globally blocked IPs. This is mainly used to
    # block access to malicious IPs that are known to cause issues on the
    # internet.
    ip saddr @globally_blocked_ipv4s drop
    ip6 saddr @globally_blocked_ipv6s drop
    ip daddr @globally_blocked_ipv4s drop
    ip6 daddr @globally_blocked_ipv6s drop

    # If we are using @private_ipv4_cidrs as source address, we allow all
    # established,related,new traffic because this is outgoing traffic.
    ip saddr @private_ipv4_cidrs ct state established,related,new counter accept

    # If we are using clover_ephemeral, that means we are using ipsec. We need
    # to allow traffic for the private communication and block via firewall
    # rules through @allowed_ipv4_tcp/udp_port_tuple and @allowed_ipv6_tcp/udp_port_tuple
    # in the next section of rules.
    ip6 daddr fd00::1:0:0:0/80 counter accept
    ip6 saddr fd00::1:0:0:0/80 counter accept

    # Allow TCP and UDP traffic into the VM using any address, such as;
    #  - public ipv4
    #  - private ipv4
    #  - public ipv6 (guest_ephemeral)
    #  - private ipv6
    #  - private clover ephemeral ipv6
    ip saddr . tcp dport @allowed_ipv4_tcp_port_tuple ct state established,related,new counter accept
    ip saddr . udp dport @allowed_ipv4_udp_port_tuple ct state established,related,new counter accept
    ip6 saddr . tcp dport @allowed_ipv6_tcp_port_tuple ct state established,related,new counter accept
    ip6 saddr . udp dport @allowed_ipv6_udp_port_tuple ct state established,related,new counter accept

    # Allow outgoing traffic from the VM using the following addresses as
    # source address.
    ip6 saddr @private_ipv6_cidrs ct state established,related,new counter accept
    ip6 saddr fd00::/80 ct state established,related,new counter accept

    # Allow incoming traffic to the VM using the following addresses as
    # destination address. This is needed to allow the return traffic.
    ip6 daddr @private_ipv6_cidrs ct state established,related counter accept
    ip6 daddr fd00::/80 ct state established,related counter accept
    ip daddr @private_ipv4_cidrs ct state established,related counter accept

    # Allow ping for all
    ip saddr 0.0.0.0/0 icmp type echo-request counter accept
    ip daddr 0.0.0.0/0 icmp type echo-request counter accept
    ip saddr 0.0.0.0/0 icmp type echo-reply counter accept
    ip daddr 0.0.0.0/0 icmp type echo-reply counter accept
    ip6 saddr ::/0 icmpv6 type echo-request counter accept
    ip6 daddr ::/0 icmpv6 type echo-request counter accept
    ip6 saddr ::/0 icmpv6 type echo-reply counter accept
    ip6 daddr ::/0 icmpv6 type echo-reply counter accept

    # Allow load balancer traffic
# The replies of the other VMs of the load balancer to requests that this
# VM's load balancer passed on to them. They leave for the client, so the
# rules for return traffic to the VM's own addresses don't match them.
ip saddr . tcp sport { 10.0.0.2 . 443 } ct state established,related,new counter accept
ip6 saddr . tcp sport { fd00::2 . 443 } ct state established,related,new counter accept

# The requests that the other VMs of the load balancer pass on to this VM.
# They come from the private address of the other VM, with any source port,
# and are already translated to the application port.
ip saddr . tcp dport { 10.0.0.2 . 8443 } ct state established,related,new counter accept
ip6 saddr . tcp dport { fd00::2 . 8443 } ct state established,related,new counter accept

# The traffic that is routed to the local VM from the load balancer
# is marked with 0x00B1C100D. We need to allow this traffic to
# the local VM.
meta mark 0x00B1C100D ip saddr . tcp dport @allowed_ipv4_lb_dest_set ct state established,related,new counter accept
meta mark 0x00B1C100D ip6 saddr . tcp dport @allowed_ipv6_lb_dest_set ct state established,related,new counter accept

  }
}
ADD_RULES

      expect { nx.update_firewall_rules }.to exit({"msg" => "firewall rule is added"})
    end

    it "populates load balancer destination sets and adds related rules when there is a single load balancer vm" do
      GloballyBlockedDnsname.create(dns_name: "blockedhost.com", ip_list: ["123.123.123.123", "2a00:1450:400e:811::200e"])
      create_firewall_rules

      lb = LoadBalancer.create(
        name: "test-lb",
        health_check_protocol: "http",
        health_check_endpoint: "/health",
        project_id: project.id,
        private_subnet_id: ps.id,
      )
      LoadBalancerPort.create(load_balancer_id: lb.id, src_port: 443, dst_port: 8443)
      LoadBalancerVm.create(load_balancer_id: lb.id, vm_id: vm.id)

      expect(sshable).to receive(:_cmd).with("sudo ip netns exec #{vm.inhost_name} nft --file -", stdin: <<ADD_RULES, log: :on_error)
# An nftables idiom for idempotent re-create of a named entity: merge
# in an empty table (a no-op if the table already exists) and then
# delete, before creating with a new definition.
table inet fw_table;
delete table inet fw_table;
table inet fw_table {
  set allowed_ipv4_tcp_port_tuple {
    type ipv4_addr . inet_service;
    flags interval;
elements = {1.1.1.1/32 . 22,10.10.10.0/26 . 80-9999,123.123.123.64/26 . 9000-15999,123.123.123.64/27 . 8080-8999}
  }

  set allowed_ipv4_udp_port_tuple {
    type ipv4_addr . inet_service;
    flags interval;

  }

  set allowed_ipv4_lb_dest_set {
    type ipv4_addr . inet_service;
    flags interval;
elements = {10.10.10.0/26 . 8443}
  }

  set allowed_ipv6_tcp_port_tuple {
    type ipv6_addr . inet_service;
    flags interval;
elements = {fd00::/64 . 0-9999,fd00::1/128 . 10000-65535}
  }

  set allowed_ipv6_udp_port_tuple {
    type ipv6_addr . inet_service;
    flags interval;

  }

  set allowed_ipv6_lb_dest_set {
    type ipv6_addr . inet_service;
    flags interval;
elements = {fd00::/64 . 8443}
  }

  set private_ipv4_cidrs {
    type ipv4_addr;
    flags interval;
    elements = {
      10.0.0.1/32
    }
  }

  set private_ipv6_cidrs {
    type ipv6_addr
    flags interval
    elements = { fd00::1/128 }
  }

  set globally_blocked_ipv4s {
    type ipv4_addr;
    flags interval;
elements = {123.123.123.123/32}
  }

  set globally_blocked_ipv6s {
    type ipv6_addr;
    flags interval;
elements = {2a00:1450:400e:811::200e/128}
  }

  chain forward_ingress {
    type filter hook forward priority filter; policy drop;

    # Destination port 111 is reserved for the portmapper. We block it to
    # prevent abuse.
    meta l4proto { tcp, udp } th dport 111 drop

    # Drop all traffic from globally blocked IPs. This is mainly used to
    # block access to malicious IPs that are known to cause issues on the
    # internet.
    ip saddr @globally_blocked_ipv4s drop
    ip6 saddr @globally_blocked_ipv6s drop
    ip daddr @globally_blocked_ipv4s drop
    ip6 daddr @globally_blocked_ipv6s drop

    # If we are using @private_ipv4_cidrs as source address, we allow all
    # established,related,new traffic because this is outgoing traffic.
    ip saddr @private_ipv4_cidrs ct state established,related,new counter accept

    # If we are using clover_ephemeral, that means we are using ipsec. We need
    # to allow traffic for the private communication and block via firewall
    # rules through @allowed_ipv4_tcp/udp_port_tuple and @allowed_ipv6_tcp/udp_port_tuple
    # in the next section of rules.
    ip6 daddr fd00::1:0:0:0/80 counter accept
    ip6 saddr fd00::1:0:0:0/80 counter accept

    # Allow TCP and UDP traffic into the VM using any address, such as;
    #  - public ipv4
    #  - private ipv4
    #  - public ipv6 (guest_ephemeral)
    #  - private ipv6
    #  - private clover ephemeral ipv6
    ip saddr . tcp dport @allowed_ipv4_tcp_port_tuple ct state established,related,new counter accept
    ip saddr . udp dport @allowed_ipv4_udp_port_tuple ct state established,related,new counter accept
    ip6 saddr . tcp dport @allowed_ipv6_tcp_port_tuple ct state established,related,new counter accept
    ip6 saddr . udp dport @allowed_ipv6_udp_port_tuple ct state established,related,new counter accept

    # Allow outgoing traffic from the VM using the following addresses as
    # source address.
    ip6 saddr @private_ipv6_cidrs ct state established,related,new counter accept
    ip6 saddr fd00::/80 ct state established,related,new counter accept

    # Allow incoming traffic to the VM using the following addresses as
    # destination address. This is needed to allow the return traffic.
    ip6 daddr @private_ipv6_cidrs ct state established,related counter accept
    ip6 daddr fd00::/80 ct state established,related counter accept
    ip daddr @private_ipv4_cidrs ct state established,related counter accept

    # Allow ping for all
    ip saddr 0.0.0.0/0 icmp type echo-request counter accept
    ip daddr 0.0.0.0/0 icmp type echo-request counter accept
    ip saddr 0.0.0.0/0 icmp type echo-reply counter accept
    ip daddr 0.0.0.0/0 icmp type echo-reply counter accept
    ip6 saddr ::/0 icmpv6 type echo-request counter accept
    ip6 daddr ::/0 icmpv6 type echo-request counter accept
    ip6 saddr ::/0 icmpv6 type echo-reply counter accept
    ip6 daddr ::/0 icmpv6 type echo-reply counter accept

    # Allow load balancer traffic
# The replies of the other VMs of the load balancer to requests that this
# VM's load balancer passed on to them. They leave for the client, so the
# rules for return traffic to the VM's own addresses don't match them.



# The requests that the other VMs of the load balancer pass on to this VM.
# They come from the private address of the other VM, with any source port,
# and are already translated to the application port.



# The traffic that is routed to the local VM from the load balancer
# is marked with 0x00B1C100D. We need to allow this traffic to
# the local VM.
meta mark 0x00B1C100D ip saddr . tcp dport @allowed_ipv4_lb_dest_set ct state established,related,new counter accept
meta mark 0x00B1C100D ip6 saddr . tcp dport @allowed_ipv6_lb_dest_set ct state established,related,new counter accept

  }
}
ADD_RULES

      expect { nx.update_firewall_rules }.to exit({"msg" => "firewall rule is added"})
    end

    describe "requests passed on by other VMs of the load balancer" do
      let(:lb) { Prog::Vnet::LoadBalancerNexus.assemble_with_multiple_ports(ps.id, name: "test-lb", ports: [[80, 8080]]).subject }

      def create_neighbor(num)
        create_vm(name: "neighbor-#{num}", vm_host_id: vmh.id, project_id: project.id).tap do |neighbor|
          Nic.create(
            private_subnet_id: ps.id,
            vm_id: neighbor.id,
            private_ipv4: "10.0.0.#{num}/32",
            private_ipv6: "fd10:9b0b:6b4b:8fbb:#{num}::/79",
            mac: "00:00:00:00:00:0#{num}",
            name: "nic#{num}",
            state: "active",
          )
        end
      end

      def allowed_requests
        prog = described_class.new(Strand[@st.id])
        ruleset = nil
        expect(prog.vm.vm_host.sshable).to receive(:_cmd) { |_, stdin:, **| ruleset = stdin }
        expect { prog.update_firewall_rules }.to exit({"msg" => "firewall rule is added"})
        ruleset.scan(/^(ip6?) saddr \. tcp dport \{ (.*) \} ct state established,related,new counter accept$/).to_h { |family, elements| [family, elements.split(", ")] }
      end

      before do
        lb.add_vm(vm)
        lb.add_vm(create_neighbor(2))
      end

      it "allows only VMs of the same load balancer, and only its application ports" do
        create_neighbor(3)
        other_lb = Prog::Vnet::LoadBalancerNexus.assemble(ps.id, name: "other-lb", src_port: 80, dst_port: 9090).subject
        other_lb.add_vm(create_neighbor(4))

        expect(allowed_requests).to eq({
          "ip" => ["10.0.0.2 . 8080"],
          "ip6" => ["fd10:9b0b:6b4b:8fbb:2::2 . 8080"],
        })
      end

      it "follows VMs that join and leave the load balancer" do
        neighbor = create_neighbor(3)
        lb.add_vm(neighbor)
        expect(allowed_requests["ip"]).to contain_exactly("10.0.0.2 . 8080", "10.0.0.3 . 8080")

        lb.remove_vm(neighbor)
        expect(allowed_requests["ip"]).to eq ["10.0.0.2 . 8080"]
      end

      it "follows the ports, and lists an application port that several of them share once" do
        lb.add_port(443, 8080)
        lb.add_port(8443, 9443)
        expect(allowed_requests["ip"]).to contain_exactly("10.0.0.2 . 8080", "10.0.0.2 . 9443")

        lb.remove_port(lb.ports_dataset.first(src_port: 8443))
        expect(allowed_requests["ip"]).to eq ["10.0.0.2 . 8080"]
      end

      it "allows only the address family that the load balancer uses" do
        lb.update(stack: "ipv4")
        expect(allowed_requests.keys).to eq ["ip"]

        lb.update(stack: "ipv6")
        expect(allowed_requests.keys).to eq ["ip6"]
      end
    end

    it "does not pass elements if there are not fw rules and ipv6 is disabled" do
      # An address to block but not discovered the ip_list, yet.
      GloballyBlockedDnsname.create(dns_name: "blockedhost.com", ip_list: nil)
      GloballyBlockedDnsname.create(dns_name: "blockedhost6.com", ip_list: ["2a00:1450:400e:811::200e"])

      project.set_ff_ipv6_disabled(true)

      expect(sshable).to receive(:_cmd).with("sudo ip netns exec #{vm.inhost_name} nft --file -", stdin: <<ADD_RULES, log: :on_error)
# An nftables idiom for idempotent re-create of a named entity: merge
# in an empty table (a no-op if the table already exists) and then
# delete, before creating with a new definition.
table inet fw_table;
delete table inet fw_table;
table inet fw_table {
  set allowed_ipv4_tcp_port_tuple {
    type ipv4_addr . inet_service;
    flags interval;

  }

  set allowed_ipv4_udp_port_tuple {
    type ipv4_addr . inet_service;
    flags interval;

  }

  set allowed_ipv4_lb_dest_set {
    type ipv4_addr . inet_service;
    flags interval;

  }

  set allowed_ipv6_tcp_port_tuple {
    type ipv6_addr . inet_service;
    flags interval;

  }

  set allowed_ipv6_udp_port_tuple {
    type ipv6_addr . inet_service;
    flags interval;

  }

  set allowed_ipv6_lb_dest_set {
    type ipv6_addr . inet_service;
    flags interval;

  }

  set private_ipv4_cidrs {
    type ipv4_addr;
    flags interval;
    elements = {
      10.0.0.1/32
    }
  }

  set private_ipv6_cidrs {
    type ipv6_addr
    flags interval
    elements = { fd00::1/128 }
  }

  set globally_blocked_ipv4s {
    type ipv4_addr;
    flags interval;

  }

  set globally_blocked_ipv6s {
    type ipv6_addr;
    flags interval;

  }

  chain forward_ingress {
    type filter hook forward priority filter; policy drop;

    # Destination port 111 is reserved for the portmapper. We block it to
    # prevent abuse.
    meta l4proto { tcp, udp } th dport 111 drop

    # Drop all traffic from globally blocked IPs. This is mainly used to
    # block access to malicious IPs that are known to cause issues on the
    # internet.
    ip saddr @globally_blocked_ipv4s drop
    ip6 saddr @globally_blocked_ipv6s drop
    ip daddr @globally_blocked_ipv4s drop
    ip6 daddr @globally_blocked_ipv6s drop

    # If we are using @private_ipv4_cidrs as source address, we allow all
    # established,related,new traffic because this is outgoing traffic.
    ip saddr @private_ipv4_cidrs ct state established,related,new counter accept

    # If we are using clover_ephemeral, that means we are using ipsec. We need
    # to allow traffic for the private communication and block via firewall
    # rules through @allowed_ipv4_tcp/udp_port_tuple and @allowed_ipv6_tcp/udp_port_tuple
    # in the next section of rules.
    ip6 daddr ::/0 counter accept
    ip6 saddr ::/0 counter accept

    # Allow TCP and UDP traffic into the VM using any address, such as;
    #  - public ipv4
    #  - private ipv4
    #  - public ipv6 (guest_ephemeral)
    #  - private ipv6
    #  - private clover ephemeral ipv6
    ip saddr . tcp dport @allowed_ipv4_tcp_port_tuple ct state established,related,new counter accept
    ip saddr . udp dport @allowed_ipv4_udp_port_tuple ct state established,related,new counter accept
    ip6 saddr . tcp dport @allowed_ipv6_tcp_port_tuple ct state established,related,new counter accept
    ip6 saddr . udp dport @allowed_ipv6_udp_port_tuple ct state established,related,new counter accept

    # Allow outgoing traffic from the VM using the following addresses as
    # source address.
    ip6 saddr @private_ipv6_cidrs ct state established,related,new counter accept
    ip6 saddr ::/0 ct state established,related,new counter accept

    # Allow incoming traffic to the VM using the following addresses as
    # destination address. This is needed to allow the return traffic.
    ip6 daddr @private_ipv6_cidrs ct state established,related counter accept
    ip6 daddr ::/0 ct state established,related counter accept
    ip daddr @private_ipv4_cidrs ct state established,related counter accept

    # Allow ping for all
    ip saddr 0.0.0.0/0 icmp type echo-request counter accept
    ip daddr 0.0.0.0/0 icmp type echo-request counter accept
    ip saddr 0.0.0.0/0 icmp type echo-reply counter accept
    ip daddr 0.0.0.0/0 icmp type echo-reply counter accept
    ip6 saddr ::/0 icmpv6 type echo-request counter accept
    ip6 daddr ::/0 icmpv6 type echo-request counter accept
    ip6 saddr ::/0 icmpv6 type echo-reply counter accept
    ip6 daddr ::/0 icmpv6 type echo-reply counter accept

    # Allow load balancer traffic

  }
}
ADD_RULES
      expect { nx.update_firewall_rules }.to exit({"msg" => "firewall rule is added"})
    end

    it "populates udp rules separately from tcp rules" do
      firewall.replace_firewall_rules([
        {cidr: "1.1.1.1/32", port_range: Sequel.pg_range(22..22), protocol: "tcp"},
        {cidr: "0.0.0.0/0", port_range: Sequel.pg_range(53..53), protocol: "udp"},
        {cidr: "fd00::1/128", port_range: Sequel.pg_range(8080..8080), protocol: "tcp"},
        {cidr: "::/0", port_range: Sequel.pg_range(53..53), protocol: "udp"},
      ])

      expect(sshable).to receive(:_cmd).with("sudo ip netns exec #{vm.inhost_name} nft --file -", stdin: <<ADD_RULES, log: :on_error)
# An nftables idiom for idempotent re-create of a named entity: merge
# in an empty table (a no-op if the table already exists) and then
# delete, before creating with a new definition.
table inet fw_table;
delete table inet fw_table;
table inet fw_table {
  set allowed_ipv4_tcp_port_tuple {
    type ipv4_addr . inet_service;
    flags interval;
elements = {1.1.1.1/32 . 22}
  }

  set allowed_ipv4_udp_port_tuple {
    type ipv4_addr . inet_service;
    flags interval;
elements = {0.0.0.0/0 . 53}
  }

  set allowed_ipv4_lb_dest_set {
    type ipv4_addr . inet_service;
    flags interval;

  }

  set allowed_ipv6_tcp_port_tuple {
    type ipv6_addr . inet_service;
    flags interval;
elements = {fd00::1/128 . 8080}
  }

  set allowed_ipv6_udp_port_tuple {
    type ipv6_addr . inet_service;
    flags interval;
elements = {::/0 . 53}
  }

  set allowed_ipv6_lb_dest_set {
    type ipv6_addr . inet_service;
    flags interval;

  }

  set private_ipv4_cidrs {
    type ipv4_addr;
    flags interval;
    elements = {
      10.0.0.1/32
    }
  }

  set private_ipv6_cidrs {
    type ipv6_addr
    flags interval
    elements = { fd00::1/128 }
  }

  set globally_blocked_ipv4s {
    type ipv4_addr;
    flags interval;

  }

  set globally_blocked_ipv6s {
    type ipv6_addr;
    flags interval;

  }

  chain forward_ingress {
    type filter hook forward priority filter; policy drop;

    # Destination port 111 is reserved for the portmapper. We block it to
    # prevent abuse.
    meta l4proto { tcp, udp } th dport 111 drop

    # Drop all traffic from globally blocked IPs. This is mainly used to
    # block access to malicious IPs that are known to cause issues on the
    # internet.
    ip saddr @globally_blocked_ipv4s drop
    ip6 saddr @globally_blocked_ipv6s drop
    ip daddr @globally_blocked_ipv4s drop
    ip6 daddr @globally_blocked_ipv6s drop

    # If we are using @private_ipv4_cidrs as source address, we allow all
    # established,related,new traffic because this is outgoing traffic.
    ip saddr @private_ipv4_cidrs ct state established,related,new counter accept

    # If we are using clover_ephemeral, that means we are using ipsec. We need
    # to allow traffic for the private communication and block via firewall
    # rules through @allowed_ipv4_tcp/udp_port_tuple and @allowed_ipv6_tcp/udp_port_tuple
    # in the next section of rules.
    ip6 daddr fd00::1:0:0:0/80 counter accept
    ip6 saddr fd00::1:0:0:0/80 counter accept

    # Allow TCP and UDP traffic into the VM using any address, such as;
    #  - public ipv4
    #  - private ipv4
    #  - public ipv6 (guest_ephemeral)
    #  - private ipv6
    #  - private clover ephemeral ipv6
    ip saddr . tcp dport @allowed_ipv4_tcp_port_tuple ct state established,related,new counter accept
    ip saddr . udp dport @allowed_ipv4_udp_port_tuple ct state established,related,new counter accept
    ip6 saddr . tcp dport @allowed_ipv6_tcp_port_tuple ct state established,related,new counter accept
    ip6 saddr . udp dport @allowed_ipv6_udp_port_tuple ct state established,related,new counter accept

    # Allow outgoing traffic from the VM using the following addresses as
    # source address.
    ip6 saddr @private_ipv6_cidrs ct state established,related,new counter accept
    ip6 saddr fd00::/80 ct state established,related,new counter accept

    # Allow incoming traffic to the VM using the following addresses as
    # destination address. This is needed to allow the return traffic.
    ip6 daddr @private_ipv6_cidrs ct state established,related counter accept
    ip6 daddr fd00::/80 ct state established,related counter accept
    ip daddr @private_ipv4_cidrs ct state established,related counter accept

    # Allow ping for all
    ip saddr 0.0.0.0/0 icmp type echo-request counter accept
    ip daddr 0.0.0.0/0 icmp type echo-request counter accept
    ip saddr 0.0.0.0/0 icmp type echo-reply counter accept
    ip daddr 0.0.0.0/0 icmp type echo-reply counter accept
    ip6 saddr ::/0 icmpv6 type echo-request counter accept
    ip6 daddr ::/0 icmpv6 type echo-request counter accept
    ip6 saddr ::/0 icmpv6 type echo-reply counter accept
    ip6 daddr ::/0 icmpv6 type echo-reply counter accept

    # Allow load balancer traffic

  }
}
ADD_RULES
      expect { nx.update_firewall_rules }.to exit({"msg" => "firewall rule is added"})
    end
  end
end
