# frozen_string_literal: true

class Prog::Vnet::UpdateLoadBalancerNode < Prog::Base
  subject_is :vm
  frame_reader :load_balancer_id

  def load_balancer
    @load_balancer ||= LoadBalancer[load_balancer_id]
  end

  def inhost_name
    vm.inhost_name
  end

  def before_run
    super
    pop "VM is destroyed" unless vm
  end

  label def update_load_balancer
    # The rules are those of the load balancer that the VM is in now.
    pop "VM is in another load balancer" if vm.load_balancer && vm.load_balancer.id != load_balancer_id

    vm.load_balancer_vm_ports.select { |lvp| lvp.state == "detaching" }.sort_by(&:stack).each do |load_balancer_vm_port|
      load_balancer.remove_vm_port(load_balancer_vm_port)
    end

    pop "VM has no host" unless vm.vm_host

    # The VM has left the load balancer, or the load balancer is being deleted.
    # This is done together with the removal of the VM's last port, not in
    # another label, so that the VM can't join another load balancer, and this
    # strand can't be cancelled, in between.
    if vm.load_balancer_vm_ports_dataset.empty?
      apply_basic_nat_rules
      pop "VM has left the load balancer"
    end

    # if there is literally no up resources to balance for, we simply not do
    # load balancing.
    hop_remove_load_balancer if load_balancer.active_vm_ports_dataset.empty?

    vm.vm_host.sshable.cmd("sudo ip netns exec :inhost_name nft --file -", inhost_name:, stdin: generate_lb_based_nat_rules)
    pop "load balancer is updated"
  end

  label def remove_load_balancer
    apply_basic_nat_rules
    pop "load balancer is removed"
  end

  # For a VM that was removed from the load balancer right away, so that the
  # load balancer no longer updates it. The strand has no parent, because the
  # load balancer can be deleted meanwhile and doesn't have to wait for this.
  label def clean_up_removed_vm
    pop "VM has no host" unless vm.vm_host
    pop "VM is being destroyed" if vm.destroy_set? || vm.destroying_set?

    # An update that started before the removal can still add the old rules.
    updates = Strand.where(parent_id: load_balancer_id, prog: strand.prog, exitval: nil).all
    nap 5 if updates.any? { it.stack[0]["subject_id"] == vm.id }

    apply_basic_nat_rules unless vm.load_balancer

    # If the VM is in a load balancer again, also since a moment ago, its rules
    # can have been replaced.
    vm.load_balancer(reload: true)&.incr_update_load_balancer
    pop "load balancer rules are removed"
  end

  def apply_basic_nat_rules
    vm.vm_host.sshable.cmd("sudo ip netns exec :inhost_name nft --file -", inhost_name:, stdin: generate_nat_rules(vm.nat_ipv4, vm.private_ipv4.to_s))
  end

  def load_balancer_ports_to_work_on
    @load_balancer_ports_to_work_on ||= load_balancer.active_vm_ports { |ds| ds.eager_graph(:load_balancer_port).eager(load_balancer_vm: {vm: :nics}).order(:src_port) }
  end

  def generate_lb_based_nat_rules
    public_ipv4 = vm.ip4_string
    public_ipv6 = vm.ip6_string
    private_ipv4 = vm.private_ipv4
    private_ipv6 = vm.private_ipv6
    neighbor_ips_v4_set, neighbor_ips_v6_set = generate_lb_ip_set_definition(load_balancer_ports_to_work_on.reject { it.load_balancer_vm.vm_id == vm.id })

    balance_mode_ip4, balance_mode_ip6 = if load_balancer.algorithm == "round_robin"
      ["numgen inc", "numgen inc"]
    elsif load_balancer.algorithm == "hash_based"
      ["jhash ip saddr . tcp sport . ip daddr . tcp dport", "jhash ip6 saddr . tcp sport . ip6 daddr . tcp dport"]
    else
      fail ArgumentError, "Unsupported load balancer algorithm: #{load_balancer.algorithm}"
    end

    ipv4_prerouting = if load_balancer.ipv4_enabled?
      load_balancer_ports_to_work_on.select { |vm_port| vm_port.stack == "ipv4" }.uniq(&:load_balancer_port_id).map do |vm_port|
        port = vm_port.load_balancer_port
        ipv4_map_def = generate_lb_map_defs_ipv4(port)
        modulo = ipv4_map_def.count
        public_ipv4_rules = <<-PUBLIC_IPV4_RULES if public_ipv4
ip daddr #{public_ipv4} tcp dport #{port.src_port} ct state established,related,new counter dnat to #{balance_mode_ip4} mod #{modulo} map { #{ipv4_map_def.join(", ")} }
        PUBLIC_IPV4_RULES
        <<-IPV4_PREROUTING
#{public_ipv4_rules}ip daddr #{private_ipv4} tcp dport #{port.src_port} ct state established,related,new counter dnat to #{private_ipv4}:#{port.dst_port}
        IPV4_PREROUTING
      end.join("\n")
    end

    ipv6_prerouting = if load_balancer.ipv6_enabled?
      load_balancer_ports_to_work_on.select { |vm_port| vm_port.stack == "ipv6" }.uniq(&:load_balancer_port_id).map do |vm_port|
        port = vm_port.load_balancer_port
        ipv6_map_def = generate_lb_map_defs_ipv6(port)
        modulo = ipv6_map_def.count
        <<-IPV6_PREROUTING
ip6 daddr #{public_ipv6} tcp dport #{port.src_port} ct state established,related,new counter dnat to #{balance_mode_ip6} mod #{modulo} map { #{ipv6_map_def.join(", ")} }
ip6 daddr #{private_ipv6} tcp dport #{port.src_port} ct state established,related,new counter dnat to [#{public_ipv6}]:#{port.dst_port}
        IPV6_PREROUTING
      end.join("\n")
    end

    mark_rules = [
      *generate_mark_rules("ipv4", "ip", public_ipv4, private_ipv4),
      *generate_mark_rules("ipv6", "ip6", public_ipv6, public_ipv6),
    ]
    mark_chain, unmark_chain = mark_rules.transpose.map { it.join("\n") }

    sorted_ports = load_balancer.ports.sort_by { |port| port.src_port }
    ipv4_postrouting_rule = sorted_ports.map do |port|
      if load_balancer.ipv4_enabled?
        "ip daddr @neighbor_ips_v4 tcp dport #{port.src_port} ct state established,related,new counter snat to #{private_ipv4}"
      end
    end.join("\n")

    ipv6_postrouting_rule = sorted_ports.map do |port|
      if load_balancer.ipv6_enabled?
        "ip6 daddr @neighbor_ips_v6 tcp dport #{port.src_port} ct state established,related,new counter snat to #{private_ipv6}"
      end
    end.join("\n")

    basic_nat_prerouting, basic_nat_postrouting = generate_basic_nat_rules(vm.nat_ipv4, private_ipv4)

    <<TEMPLATE
table ip nat;
delete table ip nat;
table inet nat;
delete table inet nat;
table inet nat {
  set neighbor_ips_v4 {
    type ipv4_addr;
#{neighbor_ips_v4_set}
  }

  set neighbor_ips_v6 {
    type ipv6_addr;
#{neighbor_ips_v6_set}
  }

  # The firewall accepts the traffic that the load balancer sends to the local
  # VM by this mark. Only the first packet of a connection goes through the nat
  # chains, so the mark is set in a chain that all packets go through. Else a
  # first packet that is sent again, because it was lost, is dropped.
  chain mark_load_balanced {
    type filter hook prerouting priority mangle; policy accept;
#{mark_chain}
  }

  # Traffic that goes on to another VM has to pass the firewall without it.
  chain unmark_forwarded {
    type filter hook prerouting priority dstnat + 10; policy accept;
#{unmark_chain}
  }

  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
#{ipv4_prerouting}
#{ipv6_prerouting}

    # Basic NAT for public IPv4 to private IPv4
#{basic_nat_prerouting}
  }

  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
#{ipv4_postrouting_rule}
#{ipv6_postrouting_rule}

    # Basic NAT for private IPv4 to public IPv4
#{basic_nat_postrouting}
  }
}
TEMPLATE
  end

  # Pairs of the rule that marks traffic to the load balancer's ports at the
  # VM's public address, and the one that removes the mark again if the
  # translation gave it another destination than the VM's own.
  def generate_mark_rules(stack, family, public_address, local_address)
    return [] unless public_address && load_balancer.public_send(:"#{stack}_enabled?")

    ports = load_balancer_ports_to_work_on.select { it.stack == stack }.map { it.load_balancer_port.src_port }.uniq
    return [] if ports.empty?

    [[
      "#{family} daddr #{public_address} tcp dport { #{ports.join(", ")} } meta mark set 0x00B1C100D",
      "#{family} daddr != #{local_address} meta mark 0x00B1C100D meta mark set 0",
    ]]
  end

  def generate_lb_ip_set_definition(neighbor_vm_ports)
    return ["", ""] if neighbor_vm_ports.empty?
    ipv4_ips = neighbor_vm_ports.select { it.stack == "ipv4" }.map { it.vm.private_ipv4 }.uniq.join(", ")
    ipv6_ips = neighbor_vm_ports.select { it.stack == "ipv6" }.map { it.vm.private_ipv6 }.uniq.join(", ")
    [ipv4_ips.empty? ? "" : "elements = {#{ipv4_ips}}",
      ipv6_ips.empty? ? "" : "elements = {#{ipv6_ips}}"]
  end

  def generate_lb_map_defs(current_port, stack)
    items = load_balancer.active_vm_ports
      .select { |vm_port| vm_port.load_balancer_port.dst_port == current_port.dst_port && vm_port.stack == stack }
      .map do |vm_port|
        address = yield vm_port
        port = (vm_port.load_balancer_vm.vm_id == vm.id) ? vm_port.load_balancer_port.dst_port : vm_port.load_balancer_port.src_port
        [address.to_s, port.to_i]
      end

    items.sort!.map!.with_index do |(address, port), index|
      "#{index} : #{address} . #{port}"
    end
  end

  def generate_lb_map_defs_ipv4(current_port)
    generate_lb_map_defs(current_port, "ipv4") do |vm_port|
      vm_port.load_balancer_vm.vm.private_ipv4
    end
  end

  def generate_lb_map_defs_ipv6(current_port)
    generate_lb_map_defs(current_port, "ipv6") do |vm_port|
      (vm_port.load_balancer_vm.vm_id == vm.id) ? vm.ip6 : vm_port.load_balancer_vm.vm.private_ipv6
    end
  end

  # A VM without a public IPv4 address has nothing to translate to or from, unless
  # its host shares one, and nft rejects the whole ruleset if a rule has an empty
  # address.
  def generate_basic_nat_rules(nat_ipv4, private_ipv4)
    return ["", ""] unless nat_ipv4

    [
      "    ip daddr #{nat_ipv4} dnat to #{private_ipv4}",
      <<-POSTROUTING.chomp,
    ip saddr #{private_ipv4} ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } snat to #{nat_ipv4}
    ip saddr #{private_ipv4} ip daddr #{private_ipv4} snat to #{nat_ipv4}
      POSTROUTING
    ]
  end

  def generate_nat_rules(current_nat_ipv4, current_private_ipv4)
    prerouting, postrouting = generate_basic_nat_rules(current_nat_ipv4, current_private_ipv4)

    <<NAT
table ip nat;
delete table ip nat;
table inet nat;
delete table inet nat;
table ip nat {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
#{prerouting}
  }
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
#{postrouting}
  }
}
NAT
  end
end
