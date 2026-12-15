# frozen_string_literal: true

require_relative "../../common/lib/util"

# Lets the VMs without a public IPv4 address share the host's. In the VM's
# network namespace, VmSetup translates the VM's private address to the
# namespace's link address, which is unique on the host. The rules here
# translate that to the host's address, and forward ports of the host to VMs.
#
# The file with the rules is also the switch: VmSetup only makes a link address
# reachable if the file is there, as its rules keep other VMs and the network
# from connecting to it.
class SharedIpv4Setup
  NFTABLES_PATH = "/etc/nftables.d/shared_ipv4.conf"

  # The range that the control plane picks link addresses from.
  LINK_RANGE = "169.254.0.0/16"

  def self.enabled?
    File.exist?(NFTABLES_PATH)
  end

  def install(config)
    ruleset = generate_ruleset(config)
    # A bad file would make each later reload of the host's rules fail.
    r "nft", "--check", "--file", "-", stdin: ruleset
    safe_write_to_file(NFTABLES_PATH, ruleset)
    r "systemctl reload nftables"
  end

  def uninstall
    return unless self.class.enabled?

    rm_if_exists(NFTABLES_PATH)
    r "systemctl reload nftables"
  end

  def generate_ruleset(config)
    address = config.fetch("address")
    port_forwards = config.fetch("port_forwards").map do |forward|
      protocol, host_port, vm_address, vm_port = forward.fetch_values("protocol", "host_port", "vm_address", "vm_port")
      "    ip daddr #{address} #{protocol} dport #{host_port} dnat to #{vm_address}:#{vm_port}\n"
    end.join

    <<~NFTABLES_CONF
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
      #{port_forwards}  }

        chain forward {
          type filter hook forward priority filter; policy accept;
          # All VMs share the reputation of one address, so don't send mail from it
          ip saddr #{LINK_RANGE} tcp dport 25 ct state new counter drop
          # Keep a VM from using up the ports of the address
          ip saddr #{LINK_RANGE} ct state new add @connections_per_vm { ip saddr ct count over #{config.fetch("max_connections_per_vm")} } counter drop
          # Only a forwarded port can open a connection to a VM
          ip daddr #{LINK_RANGE} ct state established,related accept
          ip daddr #{LINK_RANGE} ct status dnat accept
          ip daddr #{LINK_RANGE} counter drop
        }

        chain postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          ip saddr #{LINK_RANGE} snat to #{address}
        }
      }
    NFTABLES_CONF
  end
end
