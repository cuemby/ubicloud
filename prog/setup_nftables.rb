# frozen_string_literal: true

class Prog::SetupNftables < Prog::Base
  subject_is :sshable, :vm_host
  frame_reader :enable_shared_ipv4

  # The blocked set holds the IPv4s a VM may take, dropping traffic to each
  # until one does. A subnet the host claims is never blocked. Some providers
  # put the host IP inside a VM subnet, so the host IPs also go to the allowed
  # set, which the host checks before the blocked set.
  label def start
    # Each run writes the host's whole state, so one that read it earlier must
    # not finish last.
    vm_host.lock!(:no_key_update)

    additional_subnets = vm_host.assigned_subnets_dataset
      .where { {family(cidr) => 4} }
      .exclude(id: AssignedHostAddress.select(:address_id))
      .all
    host_ips = vm_host.assigned_host_addresses_dataset
      .where { {family(ip) => 4} }
      .order(:ip)
      .select_map { host(:ip) }
    args = [additional_subnets.map { it.cidr.to_s }.to_json, host_ips.to_json]
    share_ipv4 = vm_host.shared_ipv4_enabled || enable_shared_ipv4
    args << shared_ipv4_config.to_json if share_ipv4
    sshable.cmd("sudo host/bin/setup-nftables.rb :shelljoin_args", shelljoin_args: args)
    vm_host.update(shared_ipv4_enabled: true) if share_ipv4

    pop "nftables was setup"
  end

  def shared_ipv4_config
    {
      address: vm_host.shared_ipv4_address,
      max_connections_per_vm: Config.shared_ipv4_max_connections_per_vm,
      port_forwards: vm_host.port_forwards_dataset.eager(:vm).all.map do |forward|
        {
          protocol: forward.protocol,
          host_port: forward.host_port,
          vm_address: forward.vm.link_ipv4.to_s,
        }
      end,
    }
  end
end
