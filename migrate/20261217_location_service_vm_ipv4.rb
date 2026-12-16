# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:location) do
      add_column :service_vm_ipv4, :boolean, null: false, default: true

      # Service VMs in AWS and GCP are always reached over IPv4.
      add_constraint(:service_vm_ipv4_optional_on_metal_only) { (service_vm_ipv4 =~ true) | ~(provider =~ %w[aws gcp]) }
    end
  end
end
