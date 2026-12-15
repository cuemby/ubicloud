# frozen_string_literal: true

require_relative "../model"

# A port of a host's shared IPv4 address that is forwarded to a VM on the host.
class VmHostPortForward < Sequel::Model
  unrestrict_primary_key

  many_to_one :vm_host, read_only: true
  many_to_one :vm, read_only: true

  def validate
    super
    errors.add(:vm_host_id, "does not share its IPv4 address") unless vm_host.shared_ipv4_enabled
    errors.add(:vm_id, "is not on the host") unless vm.vm_host_id == vm_host_id
    errors.add(:vm_id, "has its own public IPv4 address") if vm.ip4
  end
end

# Table: vm_host_port_forward
# Primary Key: (vm_host_id, protocol, host_port)
# Columns:
#  vm_host_id | uuid    |
#  protocol   | text    |
#  host_port  | integer |
#  vm_id      | uuid    | NOT NULL
#  vm_port    | integer | NOT NULL
# Indexes:
#  vm_host_port_forward_pkey        | PRIMARY KEY btree (vm_host_id, protocol, host_port)
#  vm_host_port_forward_vm_id_index | btree (vm_id)
# Check constraints:
#  host_ssh_not_forwarded | (protocol <> 'tcp'::text OR host_port <> 22)
#  ports_in_range         | (host_port >= 1 AND host_port <= 65535 AND vm_port >= 1 AND vm_port <= 65535)
#  protocol_tcp_or_udp    | (protocol = ANY (ARRAY['tcp'::text, 'udp'::text]))
# Foreign key constraints:
#  vm_host_port_forward_vm_host_id_fkey | (vm_host_id) REFERENCES vm_host(id)
#  vm_host_port_forward_vm_id_fkey      | (vm_id) REFERENCES vm(id)
