# frozen_string_literal: true

require_relative "../model"

class Location < Sequel::Model
  plugin ResourceMethods
  plugin ProviderDispatcher, __FILE__
  plugin SemaphoreMethods, :destroy, :refresh_provider_ip_ranges
  dataset_module Pagination

  one_to_one :location_credential_aws, key: :id, read_only: true
  one_to_one :location_credential_gcp, key: :id, read_only: true
  many_to_one :project
  one_to_many :postgres_resources, read_only: true
  one_to_many :private_link_services, read_only: true
  one_to_many :provider_ip_ranges, read_only: true

  plugin :association_dependencies, location_credential_aws: :destroy, location_credential_gcp: :destroy

  HETZNER_FSN1_ID = "caa7a807-36c5-8420-a75c-f906839dad71"
  HETZNER_HEL1_ID = "1f214853-0bc4-8020-b910-dffb867ef44f"
  GITHUB_RUNNERS_ID = "6b9ef786-b842-8420-8c65-c25e3d4bdf3d"
  LEASEWEB_WDC02_ID = "e0865080-9a3d-8020-a812-f5817c7afe7f"

  HETZNER_FSN1_UBID = "10saktg1sprp3mxefj1m3kppq2"
  HETZNER_HEL1_UBID = "103wgmgmrbrj0q48dzyw6fvt4z"
  GITHUB_RUNNERS_UBID = "10defff1nr8a2hhjw4qhx9ffkt"
  LEASEWEB_WDC02_UBID = "10w235104t7p1n09fb0bwfbz7z"

  dataset_module do
    def for_project(project_id)
      where(Sequel[project_id:] | {project_id: nil})
    end

    def visible_or_for_project(project_id, visible_location_names)
      where(Sequel.|([project_id:], {project_id: nil, visible: true}, name: visible_location_names))
    end
  end

  # The public locations that offer PostgreSQL. AWS locations are only offered if
  # they are visible.
  def self.postgres_locations(visible_gcp_names = nil)
    where(project_id: nil, name: Config.postgres_location_names)
      .or(provider: "aws", project_id: nil, visible: true)
      .or(provider: "gcp", project_id: nil, name: visible_gcp_names || [])
      .order(:display_name)
      .all
  end

  # Shows public locations to every project, or hides them, by setting
  # their visible flag. Hiding keeps the locations and their resources;
  # projects that already have resources in a hidden location still see
  # it. Fails without changing anything unless every name is that of a
  # public location. Returns the names of the locations it changed.
  def self.set_public_visibility(names, visible:)
    ds = where(project_id: nil, name: names)
    unknown = names - ds.select_map(:name)
    fail "no public location named #{unknown.join(", ")}" unless unknown.empty?

    ds = ds.exclude(visible:)
    changed = ds.select_order_map(:name)
    ds.update(visible:)
    changed
  end

  def visible_or_for_project?(proj_id, visible_location_names)
    (visible && project_id.nil?) || project_id == proj_id || visible_location_names.include?(name)
  end

  def path
    "/private-location/#{ui_name}"
  end

  # Private locations hold only PostgreSQL resources and the private link
  # services exposing them.
  def has_resources?
    return true unless postgres_resources_dataset.empty?

    !private_link_services_dataset.empty?
  end

  def aws?
    provider == "aws"
  end

  def gcp?
    provider == "gcp"
  end

  def metal?
    !aws? && !gcp?
  end

  def provider_dispatcher_group_name
    case provider
    when "aws", "gcp"
      provider
    else
      "metal"
    end
  end

  # Bare cloud region as expected by AWS ip-ranges.json / GCP cloud.json,
  # regardless of any operator-added prefixes (e.g. "gcp-us-east4" -> "us-east4").
  def metering_region
    name.sub(/^gcp-/, "")
  end
end

# Table: location
# Columns:
#  id              | uuid    | PRIMARY KEY
#  display_name    | text    | NOT NULL
#  name            | text    | NOT NULL
#  ui_name         | text    | NOT NULL
#  visible         | boolean | NOT NULL
#  provider        | text    | NOT NULL
#  project_id      | uuid    |
#  dns_suffix      | text    |
#  byoc            | boolean | NOT NULL DEFAULT false
#  dedicated       | boolean | NOT NULL DEFAULT false
#  service_vm_ipv4 | boolean | NOT NULL DEFAULT true
# Indexes:
#  location_pkey                         | PRIMARY KEY btree (id)
#  location_project_id_display_name_uidx | UNIQUE btree (project_id, display_name)
#  location_project_id_ui_name_uidx      | UNIQUE btree (project_id, ui_name)
# Check constraints:
#  service_vm_ipv4_optional_on_metal_only | (service_vm_ipv4 IS TRUE OR (provider <> ALL (ARRAY['aws'::text, 'gcp'::text])))
# Foreign key constraints:
#  location_project_id_fkey | (project_id) REFERENCES project(id)
#  location_provider_fkey   | (provider) REFERENCES provider(name)
# Referenced By:
#  detachable_volume                  | detachable_volume_location_id_fkey                  | (location_id) REFERENCES location(id)
#  firewall                           | firewall_location_id_fkey                           | (location_id) REFERENCES location(id)
#  gcp_vpc                            | gcp_vpc_location_id_fkey                            | (location_id) REFERENCES location(id)
#  github_installation_private_subnet | github_installation_private_subnet_location_id_fkey | (location_id) REFERENCES location(id)
#  github_runner                      | github_runner_location_id_fkey                      | (location_id) REFERENCES location(id)
#  inference_endpoint                 | inference_endpoint_location_id_fkey                 | (location_id) REFERENCES location(id)
#  inference_router                   | inference_router_location_id_fkey                   | (location_id) REFERENCES location(id)
#  kubernetes_cluster                 | kubernetes_cluster_location_id_fkey                 | (location_id) REFERENCES location(id)
#  kubernetes_etcd_backup             | kubernetes_etcd_backup_location_id_fkey             | (location_id) REFERENCES location(id)
#  location_az                        | location_aws_az_location_id_fkey                    | (location_id) REFERENCES location(id) ON DELETE CASCADE
#  location_credential_aws            | location_credential_aws_id_fkey                     | (id) REFERENCES location(id)
#  location_credential_gcp            | location_credential_gcp_id_fkey                     | (id) REFERENCES location(id)
#  machine_image                      | machine_image_location_id_fkey                      | (location_id) REFERENCES location(id)
#  machine_image_store                | machine_image_store_location_id_fkey                | (location_id) REFERENCES location(id)
#  minio_cluster                      | minio_cluster_location_id_fkey                      | (location_id) REFERENCES location(id)
#  network_volume                     | network_volume_location_id_fkey                     | (location_id) REFERENCES location(id)
#  parseable_resource                 | parseable_resource_location_id_fkey                 | (location_id) REFERENCES location(id)
#  postgres_resource                  | postgres_resource_location_id_fkey                  | (location_id) REFERENCES location(id)
#  postgres_timeline                  | postgres_timeline_location_id_fkey                  | (location_id) REFERENCES location(id)
#  private_subnet                     | private_subnet_location_id_fkey                     | (location_id) REFERENCES location(id)
#  provider_ip_range                  | provider_ip_range_location_id_fkey                  | (location_id) REFERENCES location(id) ON DELETE CASCADE
#  victoria_metrics_resource          | victoria_metrics_resource_location_id_fkey          | (location_id) REFERENCES location(id)
#  vm                                 | vm_location_id_fkey                                 | (location_id) REFERENCES location(id)
#  vm_host                            | vm_host_location_id_fkey                            | (location_id) REFERENCES location(id)
#  vm_pool                            | vm_pool_location_id_fkey                            | (location_id) REFERENCES location(id)
