# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:postgres_ingress) do
      # UBID.to_base32_n("1n") => 53
      column :id, :uuid, primary_key: true, default: Sequel.function(:gen_random_ubid_uuid, 53)
      column :created_at, :timestamptz, null: false, default: Sequel::CURRENT_TIMESTAMP
      foreign_key :vm_host_id, :vm_host, type: :uuid, null: false, unique: true
      foreign_key :vm_id, :vm, type: :uuid, null: false, unique: true
      column :state, :text, null: false, default: "new"
      column :config_digest, :text

      constraint(:valid_state, state: %w[new healthy unhealthy draining])
    end
  end
end
