# frozen_string_literal: true

class Prog::Postgres::PostgresIngressNexus < Prog::Base
  subject_is :postgres_ingress

  frame_accessor :left_dns_at

  # How long clients can use the address of an ingress after the databases'
  # strands were told to remove it from DNS
  DNS_REMOVAL_SECONDS = 60

  def self.assemble(vm_host_id)
    fail "No existing project" unless (project = Project[Config.postgres_ingress_service_project_id])
    fail "No binary configured" unless Config.postgres_ingress_binary_url && Config.postgres_ingress_binary_sha256
    fail "No existing host" unless (vm_host = VmHost[vm_host_id])
    fail "Host does not share its IPv4 address" unless vm_host.shared_ipv4_enabled

    DB.transaction do
      ubid = PostgresIngress.generate_ubid
      vm_st = Prog::Vm::Nexus.assemble_with_sshable(
        project.id,
        sshable_unix_user: "ubi",
        location_id: vm_host.location_id,
        name: ubid.to_s,
        size: Config.postgres_ingress_vm_size,
        arch: vm_host.arch,
        storage_volumes: [{encrypted: true, size_gib: 20}],
        boot_image: "ubuntu-noble",
        private_subnet_id: private_subnet(project, vm_host.location).id,
        enable_ip4: false,
        force_host_id: vm_host.id,
      )

      postgres_ingress = PostgresIngress.create_with_id(ubid.to_uuid, vm_host_id: vm_host.id, vm_id: vm_st.id)
      Strand.create_with_id(postgres_ingress, prog: "Postgres::PostgresIngressNexus", label: "start")
    end
  end

  # The ingresses of a location share a subnet, to exchange cancel requests.
  def self.private_subnet(project, location)
    name = "postgres-ingress-#{location.display_name}"
    subnet = project.private_subnets_dataset.first(location_id: location.id, name:)
    return subnet if subnet

    firewall = Firewall.create(name:, location_id: location.id, description: "Postgres ingress firewall", project_id: project.id)
    subnet = Prog::Vnet::SubnetNexus.assemble(project.id, name:, location_id: location.id, firewall_id: firewall.id).subject
    firewall.replace_firewall_rules(
      Config.control_plane_outbound_cidrs.map { {cidr: it, port_range: Sequel.pg_range(22..22)} } +
      PostgresIngress::PORTS.map { {cidr: "0.0.0.0/0", port_range: Sequel.pg_range(it..it)} } +
      [{cidr: subnet.net6.to_s, port_range: Sequel.pg_range(PostgresIngress::PEER_PORT..PostgresIngress::PEER_PORT)}],
    )
    subnet
  end
  private_class_method :private_subnet

  def before_run
    when_destroy_set? do
      hop_destroy unless %w[destroy wait_dns_removal].include?(strand.label)
    end
  end

  label def start
    nap 5 unless vm.strand.label == "wait"

    register_deadline("wait", 15 * 60, message: "finish setup")
    hop_bootstrap_rhizome
  end

  label def bootstrap_rhizome
    bud Prog::BootstrapRhizome, {"target_folder" => "postgres_ingress", "subject_id" => vm.id, "user" => "ubi"}

    hop_wait_bootstrap_rhizome
  end

  label def wait_bootstrap_rhizome
    reap(:install)
  end

  # Also installs a new version, which restarts the program and so ends the
  # open connections.
  label def install
    when_checkup_set? do
      if postgres_ingress.state == "healthy" && !postgres_ingress.available?
        postgres_ingress.change_state("unhealthy")
        nap 0
      end
    end

    case vm.sshable.d_check("install_postgres_ingress")
    when "Succeeded"
      vm.sshable.d_clean("install_postgres_ingress")
      hop_configure
    when "Failed", "NotStarted"
      try_apply_config unless postgres_ingress.state == "new"
      vm.sshable.d_run("install_postgres_ingress", "sudo", "postgres_ingress/bin/install", Config.postgres_ingress_binary_url, Config.postgres_ingress_binary_sha256)
    end
    nap 5
  end

  label def configure
    hop_install_if_upgrade_set

    when_checkup_set? do
      hop_unavailable unless postgres_ingress.available?
    end

    apply_config

    hop_forward_ports if postgres_ingress.state == "new"
    hop_wait
  end

  label def forward_ports
    forwarded_ports = postgres_ingress.vm_host.port_forwards_dataset.where(vm_id: vm.id).select_map(:host_port)
    (PostgresIngress::PORTS - forwarded_ports).each { postgres_ingress.vm_host.add_port_forward(vm:, protocol: "tcp", host_port: it) }
    # The firewalls of the databases have to let the ingress in before it is
    # used.
    postgres_ingress.refresh_databases

    hop_wait_available
  end

  label def wait_available
    hop_install_if_upgrade_set

    nap 5 unless postgres_ingress.available?

    hop_wait
  end

  label def wait
    when_checkup_set? do
      hop_unavailable unless postgres_ingress.available?
      decr_checkup
    end

    hop_install_if_upgrade_set

    decr_reconfigure

    # Look for changes instead of being told about them, as there are many ways
    # in which a database or the firewalls of its subnet can change.
    if postgres_ingress.config_changed?
      register_deadline("wait", 5 * 60, message: "apply configuration")
      hop_configure
    end

    postgres_ingress.change_state("healthy")

    nap 10
  end

  label def unavailable
    register_deadline("wait", 10 * 60, message: "become available")
    unless postgres_ingress.state == "unhealthy"
      postgres_ingress.change_state("unhealthy")
      nap 0
    end

    hop_install_if_upgrade_set

    unless postgres_ingress.available?
      try_apply_config
      nap 5
    end

    decr_checkup
    hop_wait
  end

  label def destroy
    register_deadline(nil, 15 * 60, message: "finish destroying")
    decr_destroy

    Semaphore.incr(strand.children_dataset.select(:id), "destroy")
    postgres_ingress.change_state("draining")
    self.left_dns_at = Time.now.to_i

    hop_wait_dns_removal
  end

  label def wait_dns_removal
    reap(nap: 5) do
      remaining = left_dns_at + DNS_REMOVAL_SECONDS - Time.now.to_i
      nap remaining if remaining > 0

      # This also removes the forwarded ports.
      vm.incr_destroy
      postgres_ingress.destroy
      postgres_ingress.refresh_databases

      pop "postgres ingress destroyed"
    end
  end

  def vm
    postgres_ingress.vm
  end

  private

  def hop_install_if_upgrade_set
    when_upgrade_set? do
      decr_upgrade
      register_deadline("wait", 10 * 60, message: "finish upgrade")
      hop_install
    end
  end

  def apply_config
    config_json = postgres_ingress.config_json
    vm.sshable.cmd("sudo postgres_ingress/bin/configure", stdin: config_json, log: :on_error)
    postgres_ingress.update(config_digest: Digest::SHA256.hexdigest(config_json))
  end

  def try_apply_config
    apply_config if postgres_ingress.config_changed?
  rescue *Sshable::SSH_CONNECTION_ERRORS, Sshable::SshError, Net::SSH::Exception => ex
    Clog.emit("Postgres ingress configuration failed", {postgres_ingress_configuration_failed: Util.exception_to_hash(ex, into: {ubid: postgres_ingress.ubid})})
  end
end
