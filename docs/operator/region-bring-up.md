# Region bring-up

A region is a location with bare metal hosts in it, plus a small set of
service virtual machines that the cloud runs for itself there. This page
covers what a host must provide, how to add one, how to create the
location and the shared services, and how hosts must be spread. Start
with a working control plane: [Production install](production-install.md).

Nothing here was tried against real hardware. The commands are
console snippets written from the code, to be run in
[`bin/pry`](production-install.md#ruby-console) in a control-plane
container. Run them first on a staging control plane.

This page is about bare metal hosts. Locations in AWS and GCP regions
(`provider` set to `aws` or `gcp`) provision from those clouds' APIs and
are not covered.

## Host requirements

The control plane connects to a host over SSH, installs its own software
(called rhizome) on it and then manages it. The code checks or assumes the
following; a host that does not meet one of them stalls in setup and
pages (see [Monitoring and on-call](monitoring-and-on-call.md)).

| Requirement | Where it comes from |
| --- | --- |
| Bare metal, or a machine that exposes hardware virtualization to its operating system | Virtual machines are run with Cloud Hypervisor. None of the setup steps read checks for hardware virtualization; a host without it would be expected to fail when it starts its first virtual machine (inferred) |
| x86-64 or arm64 CPU | `prog/learn_cpu.rb` fails on anything else |
| Ubuntu or Debian with `apt`, root login over SSH, and `sudo` | `prog/bootstrap_rhizome.rb` runs `apt-get` as root. The reference setup installs Ubuntu 24.04 (`Hosting::HetznerApis#reimage`); the host OS is recorded as `<id>-<version>` from `/etc/os-release` and the code mentions 24.04 and 26.04 (`prog/learn_os.rb`, `HostNexus::CUSTOM_KERNELS`). Other releases: not known |
| 1 GiB hugepages, and at least 2 GiB of memory left for the host operating system | `Prog::Vm::HostNexus#verify_hugepages` fails with "Couldn't set hugepage size to 1G" or "Insufficient memory left for the host OS" |
| Local disk space under `/var/storage`, optionally more disks mounted under the storage device directory | `prog/learn_storage.rb` records `/var/storage` as the `DEFAULT` device, reserving 5 GiB for the host and 20 GiB for logs, and one device per extra mount. Virtual machine disks live only here, see [Backup and restore](backup-and-restore.md#what-is-not-backed-up) |
| A globally routable IPv6 prefix of /112 or larger | `prog/learn_network.rb` reads `ip -6 addr show scope global`, keeps addresses in `2000::/3` with a prefix length of 112 or less, and records the largest one as the host's `net6`. Virtual machines get addresses from it. More than one equally large prefix fails the setup. A host with no such address can be set up with `ipv6_disabled: true`, without IPv6 for its virtual machines |
| Routed IPv4 subnets | Each virtual machine with a public address takes one from the subnets routed to its host. For a host with a provider API the control plane reads them from the API. For any other host it records only the host's own address, so pass the routed subnets as `ipv4_subnets:`. Virtual machines without a public address can [share the host's](#share-the-hosts-ipv4-address) for outbound connections |
| Reachable addresses | After setup, `prog/check_ip_reachability.rb` tests that every address it will hand out is reachable and pages after five failed tries |
| Outbound internet access | Hosts download Cloud Hypervisor, firmware, the storage backend, `node_exporter`, the [kernel TLS guard](hardening.md#kernel-tls-guard-on-hosts) and other tools from GitHub releases and distribution mirrors, and install packages with `apt`. See the files named under Source. Mirroring these is possible but nothing in the code supports a mirror setting; it would be a change to `rhizome/` |
| Inbound SSH from the control plane | `respirate` and `monitor` connect from wherever they run. See [Hardening](hardening.md#host-ssh-access) |

Giving every host the same hardware makes capacity planning easier, but
the code does not require it.

## Provider support

`HostProvider::API_PROVIDER_NAMES` lists the providers with an API
integration: `hetzner`, `leaseweb` and `leaseweb-eu` (a second Leaseweb
account). For them the control plane can read the host's addresses,
data center and model, rename the server, and reimage or hardware-reset
it. For a host of any other provider, or none, the control plane works
over SSH only: it cannot reimage it, power-cycle it after a failed
reboot, or learn its data center.

Credentials:

| Provider | Variables |
| --- | --- |
| Hetzner | `HETZNER_USER`, `HETZNER_PASSWORD` (Robot web service user), `HETZNER_CONNECTION_STRING` |
| Leaseweb | `LEASEWEB_API_KEY`, `LEASEWEB_EU_API_KEY` for `leaseweb-eu`, `LEASEWEB_CONNECTION_STRING` |
| Root key for setup, any provider | `HETZNER_SSH_PRIVATE_KEY`, optionally `HETZNER_SSH_PRIVATE_KEY_PASSPHRASE`, and `HETZNER_SSH_PUBLIC_KEY` (the key given to the provider's installer) |

How the root key is used: during setup the control plane logs in to the
host as `root` with `HETZNER_SSH_PRIVATE_KEY` and **replaces** root's
`authorized_keys` with the public key it generated for the host plus the
keys in `OPERATOR_SSH_PUBLIC_KEYS`, one per line
(`Prog::Vm::HostNexus#setup_ssh_keys`). The key you set up with is
therefore gone from the host afterwards. List your own operators' keys in
`OPERATOR_SSH_PUBLIC_KEYS` if you want to keep access. If the variable
is unset, the control plane uses only the key it generated, which no one
has installed yet; it is inferred that a host outside a provider API
therefore needs `HETZNER_SSH_PRIVATE_KEY` as well, an ed25519 key
accepted for `root`.

## Add a location

Create the location and give it prices; see
[Locations](locations.md#adding-a-location) for the full list, which
includes billing rates for every virtual machine family you will run
there. Service virtual machines are created in a project like any other,
so they need rates as well; with [billing off](billing.md) the rates are
still required for creation, they only never charge.

```ruby
Prog::LocationNexus.assemble(
  name: "example-loc1", display_name: "example-loc1",
  ui_name: "Example City", visible: false, provider: "ubicloud",
)
```

`provider` must be a row of the `provider` table. The migrations create
`hetzner`, `leaseweb`, `latitude`, `global`, `ubicloud`, `aws` and `gcp`;
every provider except `aws` and `gcp` counts as bare metal
(`Location#metal?`). This is the location's provider, a different thing
from the provider API of a host, below. Keep `visible: false`
until the region is ready, then use `show_locations`. Add the location to
`POSTGRES_LOCATION_NAMES` and `KUBERNETES_LOCATION_NAMES`, and to the
rollout lists, if you want those services or staged rollouts there.

`Prog::LocationNexus` also runs a strand per location that handles
scheduled maintenance for cloud-provider locations; for a bare metal
location it only waits.

## Cloudify hosts

"Cloudifying" a host is what the code calls setting it up. Hosts with a
provider API can use the admin site; any host can use a console.

**Admin site, API providers.** In the admin site open "Setup VM Hosts".
Enter one host per line as `serverID,IPv4`, pick the location (the page
lists locations that are not AWS or GCP), the family (`standard` or
`premium`), the provider, the boot images to download first, and the
storage backend version. "Install OS" reinstalls the operating system
through the provider and wipes **every disk** on the server. Leave it off
for a host you installed yourself. The page also lists hosts still being
prepared (allocation state `unprepared`).

**Console, any host.**

```ruby
Prog::Vm::HostNexus.assemble(
  "203.0.113.10",                       # the host's IPv4 address
  location_id: Location[name: "example-loc1"].id,
  family: "standard",
  default_boot_images: ["ubuntu-noble"],
  ipv4_subnets: ["203.0.113.64/28"],    # subnets routed to this host
)
```

The first argument must be an IPv4 address, because for a host without a
provider API it is recorded as the host's own address block. Add
`provider_name:` and `server_identifier:` for a provider with an API.

The setup strand then, in order: logs in with the root key and installs
its own key; installs rhizome and its gems; checks IP reachability;
learns the network, memory, operating system, CPU, storage and PCI
devices; sets up `dnsmasq`, `nftables`, hugepages and the storage backend;
downloads the boot images; reboots and verifies hugepages; and finally
changes the host from `unprepared` to `accepting`. Watch it in the admin
site under the host's strand, or in the output of `respirate`. It
registers deadlines at each stage, from ten minutes to four hours for the
boot image download, and pages when one passes.

**Boot images in production.** In `RACK_ENV=production` the control plane
downloads *all* boot images, including the Ubuntu and Debian ones, from an
S3-compatible bucket you must provide, with presigned URLs, and refuses
images whose version and SHA-256 are not in the table in
`prog/download_boot_image.rb` (`download_from_blob_storage?` and
`sha256sum`) or in your own [boot images file](boot-images.md). Without the
bucket, host setup stalls at the download. See
[External services](external-services.md#s3-compatible-buckets) for the
settings and the object naming. The exceptions are the
`custom_url:` option of `VmHost#download_boot_image`, which fetches an
image from a URL you give it, and the `RolloutBootImage` strand. The
version must still be in the checksum table.

After the first host is `accepting` and has an `ubuntu-noble` image, you
can create virtual machines on it in a project of your own; use that to
check networking and storage before offering the region.

## Share the host's IPv4 address

A virtual machine without a public IPv4 address cannot reach services that
only have IPv4, such as GitHub. A host can let these virtual machines use
its own IPv4 address for outbound connections, and forward single ports of
that address to them. This is off by default. It changes nothing for
virtual machines that have a public IPv4 address.

Turn it on for a new host with `shared_ipv4_enabled: true` in
`Prog::Vm::HostNexus.assemble`. For a host that is already set up, first
roll out the current host software (see
[Upgrades](upgrades.md#host-software-rhizome)), then:

```ruby
host = VmHost["<host ubid>"]
host.enable_shared_ipv4
```

This starts a `SetupNftables` strand, which installs the firewall rules on
the host and then marks the host as sharing its address. Wait until
`host.reload.shared_ipv4_enabled` is `true`. Virtual machines created after
that can use the address. One that was set up before can only after the
next reboot of the host, which sets up its network again. Sharing cannot
be turned off again.

What the host enforces on the shared address:

- **No outbound mail.** Connections to TCP port 25 are dropped, as one
  sender of spam would harm the reputation of the address for everyone.
  IPv6 is not affected.
- **A connection limit.** A virtual machine can have
  `SHARED_IPV4_MAX_CONNECTIONS_PER_VM` (default 2048) connections open;
  new ones above that are dropped. The count starts again from zero when
  the host reloads its firewall, which happens when a virtual machine is
  deleted, or created with a public IPv4 address. A change to the setting
  takes effect only after you restart the control-plane processes with the
  new value and then run `host.setup_nftables` again for each host that
  shares its address.
- **No inbound connections**, from outside or from other virtual machines
  on the host, except to forwarded ports.

Before turning it on, look for anything that trusts the host's IPv4
address, such as an allow list: it then also trusts every virtual machine
that shares the address. Abuse reports for the address can be about any of
them.

### Forward a port

To make a service reachable over IPv4, forward a port of the host to the
same port of a virtual machine on it that has no public IPv4 address. The
host must already share its address. No ports are forwarded by default.

```ruby
host.add_port_forward(vm: Vm["<vm ubid>"], protocol: "tcp", host_port: 5432)
host.add_port_forward(vm: Vm["<vm ubid>"], protocol: "udp", host_port: 53)
host.remove_port_forward(protocol: "udp", host_port: 53)
```

The virtual machine sees the client's address, and its own firewall rules
still apply, so they must allow the port. A virtual machine that shares
the host's address can use the forwarded port too, and appears with that
address.
Deleting the virtual machine removes its forwards.

TCP port 22 cannot be forwarded, as the control plane needs it. Do not
forward another port that the host itself serves: the forward takes it
over. One range to avoid is TCP 5500 to 5999, which hosts use to copy disks
to each other (`Prog::Storage::RemoteStorageServer::Nexus::PORT_RANGE`).

## Service projects and services

Every region runs some services as ordinary virtual machines owned by
projects of your own. Each project's UUID is a setting, which the
processes read only at start. To create a project and name it in the
settings:

```ruby
id = Project.generate_uuid
Project.create_with_id(id, name: "Dns-Service-Project")
puts id    # put this in DNS_SERVICE_PROJECT_ID, then restart the processes
```

Use one project per service or a shared one; the code accepts the same id
in several settings. Everything below is created from the console with the
`assemble` methods named; each creates virtual machines in the location,
so it needs a working host there.

| Service | Setting | Needed for | How to create |
| --- | --- | --- | --- |
| DNS servers (Knot) | `DNS_SERVICE_PROJECT_ID` | Authoritative DNS for the zones the cloud manages: ACME challenges, customer PostgreSQL host names, virtual machines, load balancers, Kubernetes, service host names | `DnsServer.create(name: "ns1.example.com")`, `DnsZone.create(name:, project_id:, neg_ttl: 30, last_purged_at: Time.now)`, `zone.add_dns_server(server)`, `Strand.create_with_id(zone, prog: "DnsZone::DnsZoneNexus", label: "wait")`, `Prog::DnsZone::SetupDnsServerVm.assemble(server, location_id:)`. Then delegate the zone to the server's addresses at your registrar. The pattern is the one in `prog/test/dns_zone.rb` |
| VictoriaMetrics | `VICTORIA_METRICS_SERVICE_PROJECT_ID`, `MONITORING_SERVICE_PROJECT_ID` | Stores metrics from hosts and resources, and the packet-loss check reads it | `Prog::VictoriaMetrics::VictoriaMetricsResourceNexus.assemble(project_id, name, location_id, admin_user, vm_size, storage_size_gib)` |
| MinIO | `MINIO_SERVICE_PROJECT_ID`, optionally `POSTGRES_SERVICE_PROJECT_ID` | Backups and write-ahead log of customer PostgreSQL, one cluster per location | `Prog::Minio::MinioClusterNexus.assemble(project_id, cluster_name, location_id, admin_user, storage_size_gib, pool_count, server_count, drive_count, vm_size)` |
| Parseable (optional) | `PARSEABLE_SERVICE_PROJECT_ID` | Log storage for PostgreSQL servers | `Prog::Parseable::ParseableResourceNexus.assemble(project_id:, name:, location_id:, admin_user:, vm_size:, storage_size_gib:)` |
| Postgres ingress (optional) | `POSTGRES_INGRESS_SERVICE_PROJECT_ID` | Lets clients without IPv6 connect to PostgreSQL through the hosts' IPv4 addresses | See [Postgres ingress](postgres-ingress.md) |
| Rollout test project | `ROLLOUTS_PROJECT_ID` | Where the host-software rollout creates its test virtual machine | an ordinary project; see [Upgrades](upgrades.md#host-software-rhizome) |

Notes, each from the code:

- The MinIO cluster is found by location: a PostgreSQL server's backups
  go to the cluster in the same location, searched first in
  `POSTGRES_SERVICE_PROJECT_ID` and then in `MINIO_SERVICE_PROJECT_ID`
  (`model/postgres/metal/postgres_timeline.rb`). The cluster's subnet is
  always created in `MINIO_SERVICE_PROJECT_ID`, so set that even if the
  cluster belongs to the other project. A location without a MinIO
  cluster cannot back up PostgreSQL: `PostgresTimeline#need_backup?`
  returns false when there is no cluster, and no page for it was found in
  the code, so check this by hand.
- If a DNS zone named `MINIO_HOST_NAME` exists in the MinIO service
  project and `ACME_EMAIL` is set, the cluster gets a publicly trusted
  certificate; otherwise it gets certificates from its own private
  authority, and clients trust that authority through the cluster's
  `root_certs` (`prog/minio/minio_cluster_nexus.rb`). The default
  `MINIO_HOST_NAME` is `minio.ubicloud.com`; change it.
- Customer PostgreSQL servers are given a DNS name only when a zone
  exists in `POSTGRES_SERVICE_PROJECT_ID` with the name the code builds:
  the location's `dns_suffix`, if set, then `POSTGRES_SERVICE_HOSTNAME_V3`
  (default `pg.ubicloud.app`). Otherwise customers connect by
  address, IPv4 if the server has one (`model/postgres/postgres_resource.rb`, `hostname` and
  `dns_zone`).
- `SetupDnsServerVm.assemble` refuses to run when the existing virtual
  machines of that DNS server disagree on the zone contents, so add
  virtual machines to a server one at a time and wait for each to finish.
- Service virtual machines are created with an `ubuntu-noble` image
  (`prog/dns_zone/setup_dns_server_vm.rb`,
  `prog/victoria_metrics/victoria_metrics_server_nexus.rb`), except MinIO,
  which needs `debian-13` (`prog/minio/minio_server_nexus.rb`). Download
  them to at least one host in the location first.
- Service virtual machines get a public IPv4 address, so their hosts need
  routed IPv4 subnets. If yours have none, turn this off for the location
  before you create any service; see
  [Service virtual machines without IPv4](locations.md#service-virtual-machines-without-ipv4).
- `CONTROL_PLANE_OUTBOUND_CIDRS` is where service virtual machines allow
  SSH from. Set it to the addresses `respirate` and `monitor` connect
  from.

Services for GitHub Actions runners, Kubernetes, inference endpoints and
load balancers have their own `..._SERVICE_PROJECT_ID` settings and are
not covered by this set of pages. For `VM_SERVICE_PROJECT_ID`, see
[Names of virtual machines](external-services.md#names-of-virtual-machines).

## Spread rules

Replicated services refuse to place two replicas on the same host. This
is on in production (`ALLOW_UNSPREAD_SERVERS` defaults to `false`
there, and to `true` everywhere else), so a region needs enough hosts for
the services you run:

| Service | Rule | Where |
| --- | --- | --- |
| Managed PostgreSQL, 1 standby (`async`) | 2 servers, so at least 2 hosts (2 data centers if the location has more than one, see below) | `model/postgres/metal/postgres_resource.rb`, `lib/option.rb` |
| Managed PostgreSQL, 2 standbys (`sync`) | 3 servers, so **at least 3 hosts** (3 data centers if the location has more than one) | same |
| DNS servers | A new server of a zone excludes the hosts of the zone's existing servers in the same location | `prog/dns_zone/setup_dns_server_vm.rb` |
| VictoriaMetrics | Same, per resource | `prog/victoria_metrics/victoria_metrics_server_nexus.rb` |
| Kubernetes control-plane nodes | Excluded by host, so at least 3 hosts for 3 nodes. In an upgrade, a new node can use the host of the node it replaces; see [Room for upgrades](locations.md#room-for-upgrades) | `prog/kubernetes/kubernetes_node_nexus.rb` |

Managed PostgreSQL picks its rule from the `data_center` values of the
hosts in the location:

- **One value, or none**: a new server avoids every host the resource
  already uses.
- **More than one value**: a new server avoids every data center the
  resource already uses. Hosts with an empty value are not candidates
  once a data center is excluded.
- **Leaseweb locations**: a new server avoids only the primary's host, so
  2 standbys can share a host.

Outside Leaseweb, servers being replaced on purpose, such as for a
resize, do not count, so their hosts can be reused. The host of an
unavailable server is not reused when the rule is by host: with 2
standbys on 3 hosts, a failed host leaves no place for a replacement
until it is repaired or another host is added.

`data_center` is read from the provider's API for hosts that have one
(`pull_data_center` for Hetzner and Leaseweb). For a host with no
provider API it stays empty. Do not turn `ALLOW_UNSPREAD_SERVERS` on to
get around a placement failure without understanding that two replicas
can then share a host and fail together.

For a first region, 3 hosts is the smallest layout that supports
everything above, with a DNS zone served from 2 of them. Fewer hosts are
fine for virtual machines alone.

## Check the region

- The hosts show `accepting` in the admin site and their strand is in
  `wait`.
- A test virtual machine in your own project starts, gets IPv6, and IPv4
  if you asked for it, and can reach the internet.
- Each service resource's strand is in `wait`, and `monitor` is
  scraping the hosts: the admin site has no pages open for them.
- Show the location: `rake 'show_locations[production,example-loc1]'`.

## Source

- `prog/location_nexus.rb`, `model/location.rb`
- `prog/vm/host_nexus.rb`, `prog/bootstrap_rhizome.rb`,
  `prog/learn_network.rb`, `prog/learn_cpu.rb`, `prog/learn_os.rb`,
  `prog/learn_storage.rb`, `prog/check_ip_reachability.rb`
- `model/host_provider.rb`, `lib/hosting/*.rb`
- `clover_admin.rb:2157-2195` and `views/admin/setup_vm_host.erb`
- `prog/download_boot_image.rb`, `model/vm_host.rb`
- Shared IPv4 address: `prog/setup_nftables.rb`,
  `model/vm_host_port_forward.rb`, `rhizome/host/lib/shared_ipv4_setup.rb`
- Host downloads: `rhizome/host/lib/vhost_block_backend.rb`,
  `cloud_hypervisor.rb`, `csum_guard_setup.rb`, `ktls_guard_setup.rb` and
  `htcat_setup.rb` in `rhizome/host/lib/`, `node_exporter_setup.rb` in
  `rhizome/common/lib/`, and other files under `rhizome/` that name a
  download URL
- `prog/dns_zone/*.rb`, `prog/test/dns_zone.rb`,
  `prog/victoria_metrics/*.rb`, `prog/minio/minio_cluster_nexus.rb`,
  `prog/parseable/parseable_resource_nexus.rb`,
  `model/postgres/metal/*.rb`, `lib/option.rb:509`
