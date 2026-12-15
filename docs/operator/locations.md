# Locations

A location is a place resources run in: a data center of bare metal
hosts, or a region of a cloud provider. Every host, virtual machine,
subnet, database and cluster belongs to one. This page covers adding
locations, choosing which ones offer PostgreSQL and Kubernetes, hiding
the locations the migrations create, and the locations rollouts update.

## Locations in the database

Locations are rows of the `location` table:

| Column | Meaning |
| --- | --- |
| `name` | Identifier used in billing rates, settings and API paths, such as `hetzner-fsn1` |
| `display_name` | Name shown in the console; unique among the locations a project sees |
| `ui_name` | Longer human readable name, such as `Germany` |
| `visible` | Whether every project is offered the location |
| `provider` | The row of the `provider` table it belongs to: `aws` and `gcp` locations are cloud regions, all others are bare metal |
| `project_id` | Empty for public locations, offered to all projects; set for a location private to one project, such as one in the customer's own cloud account |
| `byoc` | Whether the location is in the customer's own cloud account |
| `dedicated` | Whether its hosts are dedicated to single projects |

The migrations create the public locations of the Ubicloud managed
service, such as `hetzner-fsn1`, `hetzner-hel1`, `leaseweb-wdc02`,
`github-runners`, AWS regions and GCP regions. Only some of them are
visible.

A project is offered the visible public locations, its own private
locations, the locations named in its `visible_locations` feature flag,
and the locations where it already has hosts.

## Adding a location

Create a bare metal location with `Prog::LocationNexus`, from a console
such as `bin/pry`:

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
| `POSTGRES_LOCATION_NAMES` | `hetzner-fsn1,leaseweb-wdc02` | Public bare metal locations offering PostgreSQL. AWS regions, and GCP regions a project may see, are added to these |
| `KUBERNETES_LOCATION_NAMES` | `hetzner-fsn1,leaseweb-wdc02` | Locations offering Kubernetes clusters |

Both are comma separated lists of location names. They do not depend on
`visible`, so hiding a location does not stop offering PostgreSQL or
Kubernetes there: remove it from these lists as well.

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
