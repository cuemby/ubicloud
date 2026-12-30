# frozen_string_literal: true

require "acme-client"
require "openssl"

class Prog::Vnet::LoadBalancerNexus < Prog::Base
  DEFAULT_HEALTH_CHECK_ENDPOINT = "/up"

  subject_is :load_balancer
  frame_accessor :cert, :missed_vm_ids

  def self.assemble_with_multiple_ports(private_subnet_id, ports:, name: nil, algorithm: "round_robin",
    health_check_endpoint: DEFAULT_HEALTH_CHECK_ENDPOINT, health_check_interval: 30, health_check_timeout: 15,
    health_check_up_threshold: 3, health_check_down_threshold: 2, health_check_protocol: "http",
    custom_hostname_prefix: nil, custom_hostname_dns_zone_id: nil, stack: LoadBalancer::Stack::DUAL,
    cert_enabled: health_check_protocol == "https",
    hostname_version: Config.load_balancer_hostname_version_default)

    unless (ps = PrivateSubnet[private_subnet_id])
      fail "Given subnet doesn't exist with the id #{private_subnet_id}"
    end

    Validation.validate_name(name)
    custom_hostname = if custom_hostname_prefix
      Validation.validate_name(custom_hostname_prefix)
      "#{custom_hostname_prefix}.#{DnsZone[custom_hostname_dns_zone_id].name}"
    end

    Validation.validate_load_balancer_stack(stack)
    Validation.validate_load_balancer_health_check_endpoint(health_check_endpoint)
    ports = Validation.validate_load_balancer_ports(ports)

    DB.transaction do
      if cert_enabled && hostname_version == 2
        load_balancer_id, cert_id = DB[:presigned_load_balancer_cert]
          .where(load_balancer_id: DB[:presigned_load_balancer_cert]
            .order(:created_at)
            .limit(1)
            .for_update
            .skip_locked
            .select(:load_balancer_id))
          .returning(:load_balancer_id, :cert_id)
          .delete
          .first&.values_at(:load_balancer_id, :cert_id)
        Prog::Vnet::MaintainPresignedLoadBalancerCerts.schedule_strand if load_balancer_id
      end
      load_balancer_id ||= LoadBalancer.generate_uuid

      lb = LoadBalancer.create_with_id(load_balancer_id,
        private_subnet_id:, name:, algorithm:,
        custom_hostname:, custom_hostname_dns_zone_id:,
        stack:, project_id: ps.project_id,
        health_check_endpoint:,
        health_check_interval:,
        health_check_timeout:,
        health_check_up_threshold:,
        health_check_down_threshold:,
        health_check_protocol:,
        cert_enabled:,
        hostname_version:)
      ports.each { |src_port, dst_port| LoadBalancerPort.create(load_balancer_id: lb.id, src_port:, dst_port:) }
      DB[:certs_load_balancers].insert(load_balancer_id:, cert_id:) if cert_id
      Strand.create_with_id(lb, prog: "Vnet::LoadBalancerNexus", label: "wait")
    end
  end

  def self.assemble(private_subnet_id, name: nil, algorithm: "round_robin",
    health_check_endpoint: DEFAULT_HEALTH_CHECK_ENDPOINT, health_check_interval: 30, health_check_timeout: 15,
    health_check_up_threshold: 3, health_check_down_threshold: 2, health_check_protocol: "http", src_port: nil, dst_port: nil,
    custom_hostname_prefix: nil, custom_hostname_dns_zone_id: nil, stack: LoadBalancer::Stack::DUAL,
    cert_enabled: health_check_protocol == "https",
    hostname_version: Config.load_balancer_hostname_version_default)

    assemble_with_multiple_ports(private_subnet_id, name:, algorithm:, health_check_endpoint:, health_check_interval:, health_check_timeout:,
      health_check_up_threshold:, health_check_down_threshold:, health_check_protocol:, ports: [[src_port, dst_port]], custom_hostname_prefix:, custom_hostname_dns_zone_id:, stack:, cert_enabled:, hostname_version:)
  end

  label def wait
    self.cert = nil if cert && !Cert[cert]

    if cert
      when_cert_renewed_set? do
        load_balancer.vms.each do |vm|
          bud Prog::Vnet::CertServer, {"subject_id" => load_balancer.id, "vm_id" => vm.id}, :reshare_certificate
        end
        hop_wait_cert_broadcast
      end
    elsif refresh_cert_set? || load_balancer.need_certificates?
      hop_create_new_cert
    end

    when_update_load_balancer_set? do
      hop_update_vm_load_balancers
    end

    when_rewrite_dns_records_set? do
      hop_rewrite_dns_records
    end

    if missed_vm_ids
      # This updates the VMs too. A VM that had no host is not in DNS yet.
      hop_rewrite_dns_records unless (missed_vm_ids - load_balancer.unreachable_vm_ids).empty?
      nap 10
    end

    nap 86400
  end

  label def create_new_cert
    cert = Prog::Vnet::CertNexus.assemble(load_balancer.cert_hostname, load_balancer.dns_zone&.id,
      private_hostname: load_balancer.cert_private_hostname,
      num_auto_restarts: 100,
      wakeup_semaphore: "cert_renewed",
      waiting_strand_id: strand.id).subject
    load_balancer.add_cert(cert)
    self.cert = cert.id
    decr_refresh_cert
    hop_wait
  end

  label def wait_cert_broadcast
    reap_reachable do
      if cert_renewed_set?
        decr_cert_renewed
      end
      self.cert = nil
      load_balancer.certs_dataset.exclude(id: load_balancer.active_cert&.id).all do |cert|
        LoadBalancerCert[cert_id: cert.id].destroy
      end
      hop_wait
    end
  end

  label def update_vm_load_balancers
    decr_update_load_balancer
    unreachable_vm_ids = load_balancer.unreachable_vm_ids
    if !unreachable_vm_ids.empty?
      self.missed_vm_ids = unreachable_vm_ids
    elsif missed_vm_ids
      delete_from_stack("missed_vm_ids")
    end

    load_balancer.vms.each do |vm|
      # Without a host, there is nothing to connect to, but a VM that is being
      # detached still has to leave the load balancer.
      next if vm.vm_host_id && unreachable_vm_ids.include?(vm.id)

      bud Prog::Vnet::UpdateLoadBalancerNode, {"subject_id" => vm.id, "load_balancer_id" => load_balancer.id}, :update_load_balancer
    end

    hop_wait_update_vm_load_balancers
  end

  label def wait_update_vm_load_balancers
    cancel_unreachable_updates
    reap_reachable { hop_wait }
  end

  label def destroy
    decr_destroy
    Semaphore.incr(strand.children_dataset.select(:id), "destroy")
    hop_wait_destroy_children
  end

  label def wait_destroy_children
    reap(nap: 5) do
      load_balancer.vms.each do |vm|
        bud Prog::Vnet::LoadBalancerRemoveVm, {"subject_id" => vm.id, "load_balancer_id" => load_balancer.id}, :destroy_vm_ports_and_update_node
      end
      hop_wait_all_vms_removed
    end
  end

  label def wait_all_vms_removed
    reap(nap: 5) do
      load_balancer.private_subnet.incr_update_firewall_rules
      # The following if statement makes sure that it's OK to not have dns_zone
      # only if it's not in production.
      if (dns_zone = load_balancer.dns_zone) && (Config.production? || dns_zone)
        dns_zone.delete_record(record_name: load_balancer.hostname)
        if (private_hostname = load_balancer.private_hostname)
          private_dns_zone.delete_record(record_name: private_hostname)
          if load_balancer.hostname_version == 2
            dns_zone.delete_records_under("#{load_balancer.ubid}.#{load_balancer.domain}")
            private_dns_zone.delete_records_under("#{load_balancer.ubid}.private.#{load_balancer.domain}")
          end
        end
      end
      load_balancer.destroy

      pop "load balancer deleted"
    end
  end

  label def rewrite_dns_records
    decr_rewrite_dns_records

    if (dns_zone = load_balancer.dns_zone)
      hostname = load_balancer.hostname
      private_hostname = load_balancer.private_hostname

      ip_info = []
      load_balancer.dns_vms.each do |vm|
        # Insert IPv4 record if stack is ipv4 or dual, and vm has IPv4
        if load_balancer.ipv4_enabled?
          if vm.ip4_string
            ip_info << [vm.ip4_string, "A", hostname, dns_zone]
          elsif vm.ip4_enabled
            # VM will have a public IPv4 address, but it is not assigned yet
            nap 5
          end
          ip_info << [vm.private_ipv4_string, "A", private_hostname, private_dns_zone]
        end

        if load_balancer.ipv6_enabled?
          if vm.ip6_string
            ip_info << [vm.ip6_string, "AAAA", hostname, dns_zone]
          else
            # VM public IPv6 address not assigned yet
            nap 5
          end
          ip_info << [vm.private_ipv6_string, "AAAA", private_hostname, private_dns_zone]
        end
      end

      dns_zone.delete_record(record_name: hostname)
      private_dns_zone.delete_record(record_name: private_hostname) if private_hostname
      ip_info.each do |data, type, record_name, zone|
        if record_name
          zone.insert_record(
            record_name:,
            type:,
            ttl: 10,
            data:,
          )
        end
      end
    end

    load_balancer.private_subnet.incr_update_firewall_rules
    load_balancer.incr_update_load_balancer
    hop_wait
  end

  # A host can be lost while its VMs are being updated, and is only known to be
  # down some time later.
  def cancel_unreachable_updates
    updates = strand.children_dataset.where(prog: "Vnet::UpdateLoadBalancerNode", exitval: nil).all
      .to_h { [it.stack[0]["subject_id"], it.id] }
    updates = updates.slice(*(Vm.where(id: updates.keys).on_down_host.select_map(:id) - missed_vm_ids.to_a))
    return if updates.empty?

    self.missed_vm_ids = missed_vm_ids.to_a + updates.keys
    # In case a VM was being detached, which its update would have done this for
    incr_rewrite_dns_records
    Semaphore.incr(updates.values, "destroy")
  end

  # Wait for the children, except for changes to the certificate server of VMs
  # that are unreachable. These children stay, and try again until they succeed.
  def reap_reachable(&)
    reap(fallthrough: true, &)

    vm_ids = strand.children_dataset.all.map { it.stack[0]["vm_id"] if it.prog == "Vnet::CertServer" }.uniq
    yield if Vm.where(id: vm_ids).unreachable.count == vm_ids.size
    nap 1
  end

  def private_dns_zone
    @private_dns_zone ||= DnsZone[project_id: Config.load_balancer_service_project_id, name: load_balancer.domain]
  end
end
