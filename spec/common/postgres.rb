# frozen_string_literal: true

module PostgresTestHelpers
  def create_postgres_timeline(location_id:)
    t = PostgresTimeline.create(location_id:, access_key: "dummy-access-key", secret_key: "dummy-secret-key")
    Strand.create_with_id(t, prog: "Postgres::PostgresTimelineNexus", label: "start")
    t
  end

  def create_postgres_resource(project:, location_id:)
    pg = PostgresResource.create(
      location_id:,
      project:,
      name: "pg-test-#{SecureRandom.hex(4)}",
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
      target_version: PostgresResource.default_version,
      ha_type: "none",
      parent_id: nil,
      restore_target: nil,
      user_config: {},
      pgbouncer_user_config: {},
      superuser_password: "dummy-password",
      root_cert_1: "root_cert_1",
      root_cert_2: "root_cert_2",
      server_cert: "server_cert",
      server_cert_key: "server_cert_key",
      client_root_cert_1: "client_root_cert_1",
      client_root_cert_2: "client_root_cert_2",
      client_cert: "client_cert",
      client_cert_key: "client_cert_key",
    )
    Strand.create_with_id(pg, prog: "Postgres::PostgresResourceNexus", label: "start")
    pg
  end

  def create_postgres_server(
    resource:,
    timeline: create_postgres_timeline(location_id: resource.location_id),
    is_representative: true,
    timeline_access: is_representative ? "push" : "fetch"
  )
    vm = Prog::Vm::Nexus.assemble_with_sshable(resource.project_id, location_id: resource.location_id).subject
    VmStorageVolume.create(vm_id: vm.id, size_gib: resource.target_storage_size_gib, boot: false, disk_index: 1)

    ip_rand = SecureRandom.random_number(0xFFFFFF)
    AssignedVmAddress.create(dst_vm_id: vm.id, ip: "10.#{(ip_rand >> 16) & 0xFF}.#{(ip_rand >> 8) & 0xFF}.#{ip_rand & 0xFF}/32")
    vm.update(ephemeral_net6: "#{SecureRandom.hex(2)}:#{SecureRandom.hex(2)}:#{SecureRandom.hex(2)}:#{SecureRandom.hex(2)}::/79")

    s = PostgresServer.create(
      timeline:, resource:, vm_id: vm.id,
      is_representative:, synchronization_status: "ready",
      timeline_access:, version: PostgresResource.default_version,
    )
    Strand.create_with_id(s, prog: "Postgres::PostgresServerNexus", label: "start")
    s
  end

  # Make the server one that was created without an IPv4 address.
  def remove_ipv4(server)
    AssignedVmAddress.where(dst_vm_id: server.vm_id).destroy
    server.vm.associations.delete(:assigned_vm_address)
  end

  # An ingress on its own host, which shares the given address
  def create_postgres_ingress(address:, state: "new", location_id: Location::HETZNER_FSN1_ID)
    vm_host = create_vm_host(location_id:, shared_ipv4_enabled: true)
    AssignedHostAddress.create(ip: address, address_id: Address.create(cidr: address, routed_to_host_id: vm_host.id).id, host_id: vm_host.id)
    project = Project.create(name: "ingress-project")
    vm = Prog::Vm::Nexus.assemble_with_sshable(project.id, location_id:).subject
    vm.update(vm_host_id: vm_host.id)
    PostgresIngress.create(vm_host_id: vm_host.id, vm_id: vm.id, state:)
  end
end

RSpec.configure do |config|
  config.include PostgresTestHelpers
end
