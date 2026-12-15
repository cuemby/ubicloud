# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:vm_host) do
      add_column :shared_ipv4_enabled, :boolean, null: false, default: false
    end

    create_table(:vm_host_port_forward) do
      foreign_key :vm_host_id, :vm_host, type: :uuid, null: false
      column :protocol, :text, null: false
      column :host_port, :integer, null: false
      foreign_key :vm_id, :vm, type: :uuid, null: false, index: true
      column :vm_port, :integer, null: false

      primary_key [:vm_host_id, :protocol, :host_port]

      constraint(:protocol_tcp_or_udp, protocol: %w[tcp udp])
      constraint(:ports_in_range, host_port: 1..65535, vm_port: 1..65535)
      # Forwarding the SSH port would lock the control plane out of the host.
      constraint(:host_ssh_not_forwarded) { ~((protocol =~ "tcp") & (host_port =~ 22)) }
    end
  end
end
