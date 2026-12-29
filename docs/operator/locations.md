# Locations

A location is a place resources run in: a data center of bare metal
hosts, or a region of a cloud provider. Every host, virtual machine,
subnet, database and cluster belongs to one. This page covers adding
locations, choosing which ones offer PostgreSQL and Kubernetes, running
managed services without public IPv4 addresses, hiding the locations the
migrations create, and the locations rollouts update.

## Locations in the database

Locations are rows of the `location` table:

| Column | Meaning |
| --- | --- |
| `name` | Identifier used in billing rates and settings, such as `hetzner-fsn1` |
| `display_name` | Name used in console and API paths, API responses and some error messages; unique among the locations a project sees |
| `ui_name` | Name shown in the console's forms, lists and detail pages, such as `Germany` |
| `visible` | Whether every project is offered the location |
| `provider` | The row of the `provider` table it belongs to: `aws` and `gcp` locations are cloud regions, all others are bare metal |
| `project_id` | Empty for public locations, offered to all projects; set for a location private to one project, such as one in the customer's own cloud account |
| `byoc` | Whether the location is in the customer's own cloud account |
| `dedicated` | Whether its hosts are dedicated to single projects |
| `service_vm_ipv4` | Whether the virtual machines of managed services get a public IPv4 address, which is the default; see [Service virtual machines without IPv4](#service-virtual-machines-without-ipv4) |

The migrations create the public locations of the Ubicloud managed
service, such as `hetzner-fsn1`, `hetzner-hel1`, `leaseweb-wdc02`,
`github-runners`, AWS regions and GCP regions. Only some of them are
visible.

A project is offered the visible public locations, its own private
locations, the locations named in its `visible_locations` feature flag,
and the locations where it already has hosts.

## Adding a location

Create a bare metal location with `Prog::LocationNexus`, in
[`bin/pry`](production-install.md#ruby-console):

```ruby
Prog::LocationNexus.assemble(
  name: "example-loc1",
  display_name: "example-loc1",
  ui_name: "Example City",
  visible: false,
  provider: "ubicloud",
)
```

`provider` must be a row of the `provider` table; add a row first to use
a name of your own. Start with `visible: false` and make the location
visible once it has hosts and rates.

Before offering a location:

1. Add its billing rates, at least a `VmVCpu`, `VmStorage` and
   `IPAddress` rate for each family offered there, with
   `BILLING_RATES_EXTRA_DIR` (see [Billing](billing.md#billing-rates)).
   Creating a virtual machine fails in a location without a `VmVCpu` rate
   for its family.
2. Add hosts to it. The admin site's "Setup VM Host" page sets up hosts
   rented through the Hetzner and Leaseweb APIs. Other hosts reachable
   over SSH can be added from a console with
   `Prog::Vm::HostNexus.assemble(hostname, location_id: location.id)`.
3. Show it with `rake 'show_locations[production,example-loc1]'`, see
   below.

## PostgreSQL and Kubernetes locations

PostgreSQL and Kubernetes are offered in fixed lists of bare metal
locations, set by name:

| Variable | Default | Meaning |
| --- | --- | --- |
| `POSTGRES_LOCATION_NAMES` | `hetzner-fsn1,leaseweb-wdc02` | Public bare metal locations offering PostgreSQL. Visible AWS regions, and GCP regions a project may see, are added to these |
| `KUBERNETES_LOCATION_NAMES` | `hetzner-fsn1,leaseweb-wdc02` | Locations offering Kubernetes clusters |

Both are comma separated lists of location names. They do not depend on
`visible`, so hiding a bare metal location does not stop offering PostgreSQL
or Kubernetes there: remove it from these lists as well. Existing databases
stay, and can still be resized.

AWS regions are different: they offer PostgreSQL if they are visible. The
migrations create `us-east-1` and `us-west-2` hidden. If you use AWS, show
them with [`show_locations`](#hiding-seeded-locations). Visible regions are
offered for virtual machines too.

If no existing location is named in `KUBERNETES_LOCATION_NAMES`, for
example with `KUBERNETES_LOCATION_NAMES=none`, the console hides Kubernetes
and its pages say that it is not available. Projects that already have
clusters can still open them there, but cannot create more.

The create pages for PostgreSQL, virtual machines, firewalls and machine
images also say that the service is not available while no location offers it.
Machine images are only offered in locations with a machine image store, of the
project or of `MACHINE_IMAGES_SERVICE_PROJECT_ID`.
Projects with the `private_locations` feature flag keep the PostgreSQL form,
because they can create their own region from it.

### Building node images before you offer Kubernetes

If `MACHINE_IMAGES_SERVICE_PROJECT_ID` is set, customers can only choose
Kubernetes versions that have a node image in the location, both for a new
cluster and for an upgrade: the latest version of the machine image
`kubernetes-v1_36`, for example, must be ready, or a host must have a boot
image of that name. A location without any is not offered, and if no location
has one, the console says so instead of showing the form. Without the setting,
all versions are offered and you must make sure that the images exist.

The admin site only builds Kubernetes node images for locations in
`KUBERNETES_LOCATION_NAMES`, and customers see Kubernetes in a location as
soon as the console has it in that list and an image is ready. To build and
test the images first, set the variable only for a console, and leave the
settings of the running processes as they are:

```sh
KUBERNETES_LOCATION_NAMES=example-loc1 bundle exec ruby --enable-frozen-string-literal bin/pry
```

```ruby
Prog::Kubernetes::BuildNodeImage.assemble(
  kubernetes_version: "v1.36",
  location_id: Location[name: "example-loc1"].id,
  image_version: "20261227.1.0",
  skip_verification: true,
)
```

`skip_verification: true` is needed: the verification creates a cluster from
`respirate`, which refuses a location that is not in its own list. So test the
image yourself before you add the location to the list. The cluster can't
finish without `KubernetesControlPlaneVCpu`, `KubernetesWorkerVCpu` and
`KubernetesWorkerStorage` [billing rates](billing.md#billing-rates) for the
location, so add those first. Then, in the same console, create a cluster with
a worker in a project of your own:

```ruby
cluster = Prog::Kubernetes::KubernetesClusterNexus.assemble(
  name: "image-test",
  project_id: "<project id>",
  location_id: Location[name: "example-loc1"].id,
  version: "v1.36",
  cp_node_count: 1,
).subject
Prog::Kubernetes::KubernetesNodepoolNexus.assemble(
  name: "image-test-np",
  node_count: 1,
  kubernetes_cluster_id: cluster.id,
)
```

It works if `cluster.reload.display_state` becomes `running`. Then remove it with
`cluster.incr_destroy`.

A build needs `KUBERNETES_SERVICE_PROJECT_ID`,
`MACHINE_IMAGES_SERVICE_PROJECT_ID`, a machine image store of that project in
the location, and an `ubuntu-resolute` image on a host.

### Room for upgrades

An upgrade replaces the nodes of a cluster one by one, and creates each new
node before it removes the old one. Keep room for one more node on every host
that runs control plane nodes: control plane nodes of a cluster must be on
different hosts, so with 3 of them on 3 hosts, a new node only fits on the
host of the node that it replaces. If there is another host with room, that
one is used. New workers can be on any host.

If there is no room, a new cluster or an upgrade waits until there is. The
cluster's page then tells the customer that there is no room at the moment,
and you get the page "No capacity left at ...".

A pod without a controller, such as one made with `kubectl run`, keeps its node
from being removed, because nothing would create it again on another node. The
cluster's page names such pods and asks the customer to delete them. Don't
drain the node with `--force`: that deletes them, and their data could be lost.

### When a host is lost

While a whole host is lost, load balancers that have a machine on it can still
be changed: the other machines and the DNS name are updated, and new public
services get their address. The machines on the lost host get the changes they
missed when it is back. A change that starts before the control plane has
noticed the loss waits until it has.

The address of a control plane node on the lost host can stay in the DNS name
of the cluster's API until the next change of that load balancer, which makes
some `kubectl` calls slow or fail.

These still wait for the host:

- Deleting a load balancer that has a machine on it.
- The end of removing a machine on it from a load balancer. The machine gets
  no more connections from the others and leaves the DNS name at once, but
  stays in the list as detaching.
- Certificates of the machines on it.

A host isn't recognized as lost if it is lost while it is being drained for a
reboot or being removed, or if one of these is started after the loss. Changes
to load balancers with a machine on it then wait until it is back, and there
is no safe way around this.

A load balancer also leaves out a machine that waits for room on a host, and
adds it when it has one.

### Who can connect to clusters

The API server's port, 443, and the port of every service of type
`LoadBalancer` are open to everyone. Customers can't limit this:
`loadBalancerSourceRanges` in a service has no effect, and there is no
warning about it. Tell customers who need a limit to enforce it in the
program itself. The API server still asks for the credentials in the
kubeconfig.

## Service virtual machines without IPv4

PostgreSQL servers, Kubernetes nodes and the virtual machines that the cloud
runs for itself get a public IPv4 address each by default. A virtual machine
with an IPv4 address is only placed on a host with a free address in a
routed IPv4 subnet, so in a location whose hosts have no such subnets, none
of them can be created.

Turn `service_vm_ipv4` off to create them with an IPv6 address only:

```ruby
Location[name: "example-loc1"].update(service_vm_ipv4: false)
```

or pass `service_vm_ipv4: false` to `Prog::LocationNexus.assemble` when you
add the location. Only bare metal locations can turn it off.

It applies to new virtual machines of:

- PostgreSQL databases, including standbys, read replicas and replacements;
- Kubernetes clusters: control plane nodes, workers and their replacements,
  and the machines that [build node images](#building-node-images-before-you-offer-kubernetes);
- DNS servers, MinIO, VictoriaMetrics and Parseable;
- the test of a [host software rollout](upgrades.md#host-software-rhizome).

The control plane then uses their IPv6 addresses, and their hostnames get
AAAA records and no A records. Customers can still ask for an IPv4 address
for their own virtual machines, which needs a routed subnet as before.

### Before you turn it off

- **The control plane needs IPv6.** `respirate` and `monitor` connect to
  these virtual machines over IPv6. If you restrict
  `CONTROL_PLANE_OUTBOUND_CIDRS`, it must have the IPv6 addresses they
  connect from.
- **The hosts should share their IPv4 address** for outbound connections.
  Service virtual machines download software from GitHub, which only has
  IPv4. Kubernetes needs this on every host that runs its nodes: by default,
  they regularly check that they can connect to `ipv4.google.com:443`, and
  there is a page if they can't. See
  [Share the host's IPv4 address](region-bring-up.md#share-the-hosts-ipv4-address).
- **Create MinIO after you turn it off.** A MinIO cluster that has IPv4
  addresses has no AAAA record, so databases without one only reach it
  through the host's shared address.
- **Existing virtual machines keep their IPv4 address**, but their
  replacements don't get one. A database loses its address when it is
  resized or fails over to a server created after the change. Turn on the
  ingress first if it has clients without IPv6. A Kubernetes cluster loses
  its addresses node by node, such as in an upgrade, and there is nothing
  like the ingress for it.

### Reaching databases

The hostname of a database without an IPv4 address always has an AAAA
record. Clients without IPv6 can connect once the location has a
[Postgres ingress](postgres-ingress.md): the hostname then also has A
records for the ingress, as it does for databases that have
an IPv4 address. Without an ingress, only clients with IPv6 can connect.

Without a [DNS zone](external-services.md#dns-zones) for the databases,
customers connect to the IPv6 address itself, and the ingress can't be used.

### Reaching Kubernetes clusters

Only clients with IPv6 can connect to a cluster whose nodes have no IPv4
address, both to its API server, which `kubectl` uses, and to the services
in it. This includes customers' own computers and their CI systems. Inside
the cluster, nodes, pods and services still have private IPv4 addresses.

- **The cluster needs a DNS zone.** The nodes join by the hostname of the API
  server, which only has AAAA records. The nodes look it up through public
  DNS resolvers, so these must be able to query your name servers. The zone's
  name is that of `KUBERNETES_SERVICE_HOSTNAME`; see
  [DNS zones](external-services.md#dns-zones).
- **Services of type `LoadBalancer` get IPv6.** Kubernetes gives services
  only IPv4 unless told otherwise. If a worker has no IPv4 address, the
  control plane changes `ipFamilyPolicy` from `SingleStack` to
  `PreferDualStack` for these services. If something in the cluster rejects
  the change, the control plane logs "Could not enable IPv6 for Kubernetes
  service", and the service can't be reached from outside.
- **The customer's programs must listen on IPv6 too.** Kubernetes does not
  translate between IPv4 and IPv6, so a program that only listens on
  `0.0.0.0` can't be reached from outside.
- **Pods may not reach a service by its public hostname** if the address they
  pick is that of the node they run on. The hostname has the address of each
  worker, and most programs try the next one, but with a single worker there
  is none. Use the service's name inside the cluster instead.

### What still needs IPv4

- **DNS servers that the internet can query over IPv4.** Many resolvers have
  no IPv6, so a zone should have name servers with an IPv4 address. Forward
  port 53 for both TCP and UDP from the host to the DNS server, and use the
  host's address for the name server's A record at your registrar. See
  [Forward a port](region-bring-up.md#forward-a-port).
- **Inference endpoints and routers, GitHub Actions runners and pools of
  virtual machines.** They ignore this setting and need routed IPv4 subnets.
- **"Force Create VM"** on the admin site's page of a host, which always
  asks for an IPv4 address.

## Hiding seeded locations

A control plane without hosts in the locations the migrations create
should not offer them. Hide them by name:

```sh
rake 'hide_locations[production,hetzner-fsn1 leaseweb-wdc02]'
```

and show them again with:

```sh
rake 'show_locations[production,hetzner-fsn1 leaseweb-wdc02]'
```

The first argument is the `RACK_ENV` to run in, the second a space
separated list of names of public locations. The tasks set the locations'
`visible` flag and print the names they changed. They delete nothing:
existing resources in a hidden location keep running, and projects with
hosts there still see it. If a name is not that of a public location,
they change nothing and fail.

To list the visible public locations:

```sh
psql "$CLOVER_DATABASE_URL" -c "SELECT name FROM location WHERE project_id IS NULL AND visible ORDER BY name"
```

Installing the control plane or running migrations never hides
locations; only these tasks do.

## Rollout stages

Boot image and rhizome rollouts, started from the admin site's
"Rollouts" page, update the hosts of a list of locations:

| Variable | Default | Meaning |
| --- | --- | --- |
| `ROLLOUT_STAGE_LOCATION_IDS` | the ids of `github-runners`, `hetzner-fsn1`, `hetzner-hel1` and `leaseweb-wdc02` | Locations whose hosts rollouts update. A boot image rollout updates them one location per stage, in this order; the admin site lists them as the rollout's location choices |
| `ROLLOUT_RHIZOME_INITIAL_LOCATION_IDS` | the ids of `hetzner-fsn1` and `leaseweb-wdc02` | Locations from each of which a rhizome rollout first updates one host and tests it with a new virtual machine, before the other hosts |

Both are comma separated lists of location ids, the UUIDs in
`location.id`. Hosts in other locations are not updated by rollouts.

## Location ids still in the code

Some behaviour is still tied to the ids of the locations of the
Ubicloud managed service, in `Location`'s constants:

- GitHub Actions runners run in `github-runners`, whose hosts also get a
  serial console and a reduced set of boot images;
- machine images in `hetzner-fsn1` and `hetzner-hel1` are found from
  either location;
- the admin site's cost and capacity pages count the hosts of
  `hetzner-fsn1`, `hetzner-hel1`, `leaseweb-wdc02` and `github-runners`;
- `ALLOCATOR_PROTECTED_LARGE_STORAGE_LOCATION_IDS` defaults to the id of
  `hetzner-fsn1`.

These do not affect locations an operator adds.
