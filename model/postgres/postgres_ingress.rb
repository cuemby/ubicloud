# frozen_string_literal: true

require "digest"
require "socket"
require_relative "../../model"

# A VM on a host that passes the PostgreSQL connections to the host's shared
# IPv4 address on to the databases of the location, over IPv6. It finds the
# database by the hostname in the TLS handshake, and doesn't decrypt anything.
# The program it runs is in postgres-ingress/.
#
# The states are:
#
# new:: being set up, not in DNS yet
# healthy:: in DNS
# unhealthy:: failed, only in DNS if no ingress of the location is healthy
# draining:: being destroyed, not in DNS anymore
class PostgresIngress < Sequel::Model
  one_to_one :strand, key: :id, read_only: true
  many_to_one :vm_host, read_only: true
  many_to_one :vm, read_only: true

  plugin ResourceMethods
  plugin SemaphoreMethods, :checkup, :destroy, :reconfigure, :upgrade
  include HealthMonitorMethods

  # The ports of the host that are forwarded to the VM, and that it connects to
  # on the databases
  PORTS = [5432, 6432].freeze

  # The port on which the ingresses of a location exchange cancel requests
  PEER_PORT = 5434

  SSL_REQUEST = [8, 80877103].pack("N2").freeze

  dataset_module do
    def in_location(location_id)
      where(vm_host_id: VmHost.where(location_id:).select(:id))
    end
  end

  # The IPv4 addresses that the hostnames of the location's databases get, or an
  # empty array if the location has no ingress that finished its setup and is not
  # being destroyed.
  def self.public_ipv4_addresses(location_id)
    by_state = in_location(location_id)
      .where(state: %w[healthy unhealthy])
      .eager(vm_host: :sshable)
      .all
      .group_by(&:state)
    # If all of them seem to have failed, it can also be the control plane that
    # has no connection, so don't take the databases offline.
    in_dns = by_state["healthy"] || by_state["unhealthy"]
    return [] unless in_dns

    Config.postgres_ingress_public_ipv4_addresses[location_id] || in_dns.map { it.vm_host.shared_ipv4_address }.sort
  end

  # The addresses that the ingresses of the location connect to databases from.
  def self.database_client_cidrs(location_id)
    in_location(location_id).eager(:vm).all.filter_map { |ingress| "#{ingress.vm.ip6_string}/128" if ingress.vm.ip6_string }.sort
  end

  def location_id
    vm_host.location_id
  end

  def databases_dataset
    PostgresResource.where(location_id:)
  end

  # Update the state, and the DNS records that depend on it. Only the strand of
  # a database changes its records, so that an older state can't win.
  def change_state(state)
    return if self.state == state

    DB.transaction do
      update(state:)
      refresh_databases
    end
  end

  # Update the DNS records and internal firewall rules of the databases.
  def refresh_databases
    PostgresResource.incr_refresh_dns_record(databases_dataset.select(:id))
  end

  # The content of the configuration file of postgres-ingress. It is the same
  # for the same state, so that a change can be detected.
  def config_json
    databases = databases_dataset
      .eager(:project, :location, representative_server: :vm, private_subnet: {firewalls: :firewall_rules})
      .order(:id)
      .all
    peers = self.class.in_location(location_id).exclude(id:).eager(vm: :nics).order(:id).all

    JSON.generate({
      max_connections_per_client: Config.postgres_ingress_max_connections_per_client,
      peers: peers.map { it.vm.private_ipv6_string },
      # Names of the oldest scheme don't have to be unique.
      databases: databases.filter_map { database_config(it) }.uniq { it[:hostname] },
    })
  end

  def config_changed?
    config_digest != Digest::SHA256.hexdigest(config_json)
  end

  # Whether a client can get through to the ingress. This takes the same way as
  # the clients do, so it also covers the host and the forwarding.
  def available?
    address = vm_host.shared_ipv4_address
    PORTS.all? do |port|
      Socket.tcp(address, port, connect_timeout: 3) do |socket|
        socket.write(SSL_REQUEST)
        !!socket.wait_readable(3) && socket.read_nonblock(1) == "S"
      end
    end
  rescue SystemCallError, SocketError, IOError => ex
    Clog.emit("Postgres ingress is unavailable", {postgres_ingress_unavailable: Util.exception_to_hash(ex, into: {ubid:})})
    false
  end

  def init_health_monitor_session
    {}
  end

  def check_pulse(session:, previous_pulse:)
    pulse = aggregate_readings(previous_pulse:, reading: available? ? "up" : "down")

    # As long as this takes, some of the clients get the address of an ingress
    # that doesn't work.
    if pulse[:reading] == "down" && pulse[:reading_rpt] > 2 && !checkup_set?(cached: false)
      incr_checkup
    end

    pulse
  end

  private

  def database_config(database)
    return unless (address = database.representative_server&.vm&.ip6_string)

    rules = database.private_subnet.firewalls.flat_map(&:firewall_rules).select { it.protocol == "tcp" && !it.ip6? }
    {
      id: database.ubid,
      hostname: database.dns_hostname,
      address:,
      allow: PORTS.to_h { |port| [port, rules.select { it.port_range.cover?(port) }.map { it.cidr.to_s }.uniq.sort] },
    }
  end
end

# Table: postgres_ingress
# Columns:
#  id            | uuid                     | PRIMARY KEY DEFAULT gen_random_ubid_uuid(53)
#  created_at    | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  vm_host_id    | uuid                     | NOT NULL
#  vm_id         | uuid                     | NOT NULL
#  state         | text                     | NOT NULL DEFAULT 'new'::text
#  config_digest | text                     |
# Indexes:
#  postgres_ingress_pkey           | PRIMARY KEY btree (id)
#  postgres_ingress_vm_host_id_key | UNIQUE btree (vm_host_id)
#  postgres_ingress_vm_id_key      | UNIQUE btree (vm_id)
# Check constraints:
#  valid_state | (state = ANY (ARRAY['new'::text, 'healthy'::text, 'unhealthy'::text, 'draining'::text]))
# Foreign key constraints:
#  postgres_ingress_vm_host_id_fkey | (vm_host_id) REFERENCES vm_host(id)
#  postgres_ingress_vm_id_fkey      | (vm_id) REFERENCES vm(id)
