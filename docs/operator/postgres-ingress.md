# Postgres ingress

Managed PostgreSQL databases have an IPv6 address, and clients with IPv6
connect to it directly. The Postgres ingress lets clients that only have
IPv4 connect too, without an IPv4 address for each database. They connect
to the [shared IPv4 address](region-bring-up.md#share-the-hosts-ipv4-address)
of a host, where a small service virtual machine passes the connection on to
the database over IPv6.

It is off by default. Nothing changes in a location until you create an
ingress there.

## How it works

Each database hostname has an AAAA record with the address of the database,
and an A record for each host with a working ingress, or for the public address
of a [gateway in front of the hosts](#hosts-behind-a-gateway). The host forwards TCP
ports 5432 and 6432 (PgBouncer) to the ingress on it. The ingress reads the
hostname at the start of the TLS handshake and connects to the same port of
that database.

The AAAA record is always written once the location has an ingress that is
ready, and for a database that has no IPv4 address of its own. Otherwise, an
AAAA record is only kept up to date if the hostname already has it.

- **Encryption is end to end.** The ingress has no certificates and cannot
  read the connection. `sslmode=verify-full` and `channel_binding=require`
  work.
- **The customer's firewall rules apply.** The ingress gets the IPv4 rules
  of the firewalls on the database's subnet, and enforces them for the
  client's real address. The database lets the ingress in with a rule in its
  internal firewall, which is added and removed for you.
- **Cancelling a query works**, such as with Ctrl-C in `psql` or with the
  query timeout of a driver.

The control plane compares the configuration of each ingress with the
databases and firewall rules every 10 seconds, and applies changes without
interrupting connections. As with the firewall of a virtual machine, removing
a rule affects new connections only.

## Requirements

- A [DNS zone](external-services.md#dns-zones) for the databases. Without one, they
  have no hostname to find them by.
- Hosts that share their IPv4 address, with TCP ports 5432 and 6432
  reachable from the internet and not used for anything else. If the hosts
  have no public IPv4 address of their own, see
  [Hosts behind a gateway](#hosts-behind-a-gateway).
- Connections from the control plane (`respirate` and `monitor`) to these
  ports on the hosts, for the health checks.
- An `ubuntu-noble` image on each of the hosts.

The ingress does not change how databases are created: by default, their
virtual machines ask for a public IPv4 address, so they are only placed on
hosts that have routed IPv4 subnets. Clients don't use that address once
the location has an ingress. To create databases without one, see
[Service virtual machines without IPv4](locations.md#service-virtual-machines-without-ipv4).

## Settings

| Setting | Default | Purpose |
| --- | --- | --- |
| `POSTGRES_INGRESS_SERVICE_PROJECT_ID` | unset | Project that owns the virtual machines. Can be the same as for other services |
| `POSTGRES_INGRESS_BINARY_URL` | unset | Where the virtual machines download the program from |
| `POSTGRES_INGRESS_BINARY_SHA256` | unset | SHA-256 digest of the program, in lower case |
| `POSTGRES_INGRESS_VM_SIZE` | `burstable-2` | Size of new virtual machines. Burstable sizes need a host that accepts slices |
| `POSTGRES_INGRESS_MAX_CONNECTIONS_PER_CLIENT` | `500` | Sessions that one client address can have through one ingress |
| `POSTGRES_INGRESS_PUBLIC_IPV4_ADDRESSES` | empty | Addresses to put in DNS instead of those of the hosts, by location. Only for [hosts behind a gateway](#hosts-behind-a-gateway) |

Restart the control-plane processes after changing them.

## Turn it on

1. Build the program for the architecture of your hosts, put it where the
   virtual machines can download it, and set the URL and digest:

   ```
   cd postgres-ingress
   CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags "-s -w" .
   sha256sum postgres-ingress
   ```

2. Roll out the current host software and turn on the shared IPv4 address on
   each host. See
   [Share the host's IPv4 address](region-bring-up.md#share-the-hosts-ipv4-address).

3. Create an ingress on each host that should have one:

   ```ruby
   Prog::Postgres::PostgresIngressNexus.assemble(VmHost["<host ubid>"].id)
   ```

When the first ingress of a location is ready, its state becomes `healthy`
and the hostnames of **all databases in the location** change: they get an
AAAA record if they had none, and their A records have the addresses of the
hosts or their gateway. This is also the case for databases that have their own IPv4 address,
so first check the limits below. Their clients use the new address for new
connections only.

Create an ingress on at least two hosts, so that one can fail.

## Hosts behind a gateway

By default, the A records have the hosts' own IPv4 addresses. If the hosts are
behind a gateway, these are inside addresses that clients can't reach. Set the
public address of the gateway for the location:

```
POSTGRES_INGRESS_PUBLIC_IPV4_ADDRESSES=<location id>=203.0.113.10
```

The location id is the UUID in `location.id`. Separate several pairs with
commas, and repeat the location id to give a location more than one address.
Locations that are not in the setting keep using the addresses of their
hosts. The control plane does not start if an id is not a UUID or an address
is not an IPv4 address, but it does not check that the location exists.

On the gateway:

- **Forward TCP ports 5432 and 6432** of the public address to the same ports
  of the hosts that have an ingress. Keep the client's source address: the
  ingress enforces the customer's firewall rules and the connection limit for
  the address it sees.
- **Check the health of each host, and stop forwarding to one that fails.**
  With a public address, DNS can't leave out a failed ingress, so nothing else
  keeps clients away from it. Check that both ports answer, for example with a
  TCP connection every few seconds. A check that also sends the PostgreSQL
  `SSLRequest` message and expects the answer `S` finds an ingress that
  accepts connections but does not work.
- **Let the control plane connect to ports 5432 and 6432 of the hosts**, at
  the hosts' own addresses, not the public one. `respirate` and `monitor` use
  them for the health checks. Without this, a new ingress never becomes
  `healthy`, and the databases don't get A records for it.

Existing databases keep their records until they are refreshed. After you
change the setting and restart the control-plane processes, refresh those of
the location:

```ruby
PostgresIngress.in_location("<location id>").first.refresh_databases
```

## When an ingress fails

This describes locations without a
[public address of a gateway](#hosts-behind-a-gateway). With one, the A records
always have that address while the location has an ingress that finished its
setup. The states and the page are the same.

The control plane connects to each ingress over the same address as clients
do, every few seconds. After three failures, the ingress gets the state
`unhealthy` and its address is removed from DNS. The records can be cached
for 10 seconds. It is added again once the ingress answers. There is a page
if that takes more than 10 minutes.

The addresses are only removed while another ingress in the location is
`healthy`. If all of them are `unhealthy`, the A records have the addresses of
all of them, including any that failed earlier. This is deliberate: the cause
can be that the control plane lost its own connection, and that must not take
every client with IPv4 offline. The tradeoff is that clients can get addresses
that don't work if the ingresses did fail. A location with a single ingress
therefore keeps its A record when that ingress fails.

As clients can still get through to an `unhealthy` ingress, the control plane
keeps applying changed databases and firewall rules to it, as long as it can
connect to its virtual machine with SSH.

Open connections through a failed host are lost. Most clients try the next
address if one does not answer, but some only try one, and fail until the
address is removed.

## Maintenance

To install a new version of the program, change the URL and digest, restart
the control-plane processes, and then, for one ingress at a time:

```ruby
PostgresIngress["<ubid>"].incr_upgrade
```

This restarts the program, which closes the connections through this
ingress. Clients have to connect again. It also works for an ingress that is
`unhealthy` or did not finish its setup, for example to replace a version that
does not start.

To remove an ingress, for example before you remove its host:

```ruby
PostgresIngress["<ubid>"].incr_destroy
```

Its address is removed from DNS a minute before the virtual machine is
destroyed. After the last ingress of a location is removed, the A records
have the databases' own IPv4 addresses again, if they have one. If the hosts
are behind a gateway, stop forwarding to the host first.

## Limits

- **Clients have to send the hostname in TLS.** `libpq` does since version
  14. Programs that use an older one need IPv6. So do clients that connect
  by address instead of by hostname, and clients that don't use TLS: these
  get the error "SSL connection is required".
- **`sslnegotiation=direct`** needs PostgreSQL 17 or newer, as without the
  ingress. The Go driver `lib/pq` does not have it, and works in its normal
  mode.
- **The database's log has the address of the ingress** for clients that use
  it, and so does `pg_stat_activity`. Rules in `pg_hba.conf` see it too. The
  log of the ingress has the client's address, together with the address and
  port that the database sees.
- **Clients behind one address share a connection limit.** Connections above
  it fail with the TLS alert "internal error", and the log of the ingress has
  the result `too_many_connections`.
- **Cancel requests sent over TLS count as sessions.** The ingress cannot tell
  them from new sessions without decrypting them, so they fail too while the
  client's address is at its connection limit. Programs that use the cancel
  functions added in `libpq` 17, such as `PQcancelBlocking`, send them this
  way. Unencrypted cancel requests still work at the limit.
- `POSTGRES_INTERNAL_FIREWALL_CIDRS` only applies to direct connections. The
  ingress does not let these networks in unless the customer's rules do.
- Virtual machines that share the address of a host connect to the ingress
  with that address. A rule that allows it allows all of them.

## Logs and metrics

On the virtual machine, `journalctl -u postgres-ingress` has a line for the
start and the end of each session, and for each connection that was rejected
and why. `http://127.0.0.1:9434/metrics` has metrics in the Prometheus
format. The control plane does not collect them.

## Source

- `model/postgres/postgres_ingress.rb`,
  `prog/postgres/postgres_ingress_nexus.rb`
- `model/postgres/postgres_resource.rb` (`public_dns_records`,
  `sync_ingress_firewall_rules`),
  `prog/postgres/postgres_resource_nexus.rb` (`refresh_dns_record`)
- `postgres-ingress/`, `rhizome/postgres_ingress/`
