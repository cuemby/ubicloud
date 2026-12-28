# Control-plane database

The control plane keeps all of its state in one PostgreSQL database: the
inventory of hosts and virtual machines, every project and account, the
encrypted secrets of your resources, the strands that drive every
workflow, billing records and the audit log. Losing it loses your cloud's
memory of itself; making it unavailable stops the control plane. Plan it
as the most important service you run.

This page is about the database that the control plane itself uses. The
PostgreSQL databases the control plane creates for customers are a
different thing; see [Backup and restore](backup-and-restore.md#customer-postgresql-databases).

Nothing here was tried against real hardware. Statements marked
"guidance" are general PostgreSQL advice, not behaviour taken from the
code.

## Requirements

| Requirement | Detail |
| --- | --- |
| PostgreSQL version | 17 or 18. The demo setup (`demo/docker-compose.yml`) runs 17.6 and the continuous integration workflows install 18 (`.github/actions/setup-clover/setup-postgres.sh`). The repository does not state a minimum; other versions are not tested here |
| Extensions | `citext` and `btree_gist`, created by a superuser before the first migration. The migrations use `citext` columns and GiST indexes (for example `migrate/20230805_billing_records.rb`) but never create the extensions; `demo/init_db.sh` does |
| Roles | The login role in `CLOVER_DATABASE_URL`, and a second role with the same name plus `_password` (for `clover`: `clover_password`). Both log in, with the same password, because the migration task reaches the second one by changing only the user name in the connection options (`bin/rake-task-runner`) |
| Privileges | Both roles need `CREATE` on the `public` schema for the first migration, as in `demo/init_db.sh`. After that the main role needs ordinary read and write access to its own tables |
| Encoding and collation | Not constrained by the code; use UTF-8 |
| Connections | At least the sum of `DB_POOL - 1` over every process you run, plus the connections respirate partitions and monitors use to listen for each other (see below), plus your own tools |

The second role exists to keep password hashes away from the main role.
The hash tables and the functions that verify a password belong to
`<user>_password`; the main role may insert, update and delete hashes and
call the verifying functions, but `REVOKE ALL ... FROM public` and the
column-level `GRANT SELECT(id)` in `migrate/ph/20230315_tables.rb` mean
it cannot read a hash. Keep that split. In particular, do not make the
main role a superuser or the owner of those tables.

## Setup

Run as a superuser on the database server. Replace the names and the
password:

```sql
CREATE ROLE clover PASSWORD '...' LOGIN;
CREATE ROLE clover_password PASSWORD '...' LOGIN;   -- same password
CREATE DATABASE clover OWNER clover;
\c clover
GRANT CREATE ON SCHEMA public TO clover;
GRANT CREATE ON SCHEMA public TO clover_password;
CREATE EXTENSION citext;
CREATE EXTENSION btree_gist;
```

`demo/init_db.sh` runs the same statements against a database the
container's superuser owns. The sketch above makes `clover` the database
owner instead; that is a choice, not something the code needs, and it was
not tested. Whichever you use, check afterwards with `\dn+ public` that
both roles have `CREATE` before running `rake prod_up`
([Production install](production-install.md#first-start)).

Run the migrations as part of every deployment; see
[Upgrades](upgrades.md#control-plane-version).

## Connection settings

`CLOVER_DATABASE_URL` is a standard PostgreSQL connection URL. Anything
the PostgreSQL client library accepts as a URL parameter can go in it,
such as `sslmode`, `connect_timeout` and `target_session_attrs`. Nothing
else in the repository documents which parameters are used, so test the
ones you add.

- **TLS.** Use `sslmode=verify-full` when the database is reached over a
  network you do not fully control. If the certificate comes from a
  private CA, put the CA certificate's PEM text in
  `CLOVER_DATABASE_ROOT_CERTS`: at start, the control plane writes it to
  `var/ca_bundles/db_ca_bundle.crt` under the application directory
  (`db.rb`). It is inferred that you then point `sslrootcert` in the URL
  at that path; the code does not do that for you.
- **Separate roles per process.** `CLOVER_DATABASE_URL_WEB`,
  `CLOVER_DATABASE_URL_RESPIRATE` and `CLOVER_DATABASE_URL_MONITOR`
  override the URL for one process type. Use them to give each process
  its own login, its own pooler or its own replica endpoint. Every
  process still needs to write.
- **Pool size and wait.** `DB_POOL` and `DATABASE_TIMEOUT`, and their
  `_WEB`, `_RESPIRATE` and `_MONITOR` forms. See
  [Production install](production-install.md#database-connection-and-pools).
- **Cloud IAM authentication.** `CLOVER_DATABASE_RDS_IAM_AUTH_ENABLED=true`
  fetches an AWS RDS IAM token instead of using a password.
  `CLOVER_DATABASE_GCP_IAM_AUTH_ENABLED=true` does the same for GCP and
  needs `CLOVER_DATABASE_GCP_CLOVER_LOGIN_SA` and, for the migration of
  the password tables, `CLOVER_DATABASE_GCP_CLOVER_PASSWORD_LOGIN_SA`.
  These exist in the code for the upstream project's own deployments; they
  were not tried here.

### Poolers

Do not put a transaction-mode connection pooler between the processes and
the database. Respirate and monitor use `LISTEN`/`NOTIFY` to find each
other and re-divide their work (`bin/monitor`, `scheduling/dispatcher.rb`),
and respirate prepares named statements; both need a session that stays
with one backend. This is inferred from how the code uses the connection,
not tested against a pooler. Connect directly, or through a session-mode
pooler, and keep `max_connections` high enough for the pool sizes you set.

### Pointing at a failover cluster

The control plane has one connection URL and reconnects by itself: when a
connection drops, respirate and monitor wait a second or two and retry
indefinitely (`handle_disconnects` in `scheduling/dispatcher.rb`, the
repartition thread in `bin/monitor`). So the simplest working design is a
stable address that always leads to the current primary: a virtual IP, a
DNS name with a short TTL, or a load balancer that health-checks for the
primary. Multi-host URLs are standard libpq syntax, but whether the
Ruby database layer used here accepts them was not checked; do not rely
on them without testing.

## High availability

The code makes no assumption about how you make the database highly
available. It needs a PostgreSQL primary that accepts writes at one
address, and that it does not lose committed data on failover. Two
generic shapes work:

1. **A managed PostgreSQL service** from your infrastructure provider,
   with a standby in a second zone and automatic failover. Least work, if
   you have such a provider. Use the TLS settings above, enable the
   provider's automated backups and point-in-time recovery, and check that
   it offers `citext` and `btree_gist`.
2. **Streaming replication that you run**: a primary and at least one
   standby, preferably in a different failure domain, with a failover
   manager (for example Patroni or repmgr) that promotes a standby and
   moves the address. Use *synchronous* replication to one standby if you
   cannot accept losing the last few seconds of writes: the control plane
   tracks what it has done to hosts in this database, and a promoted
   standby that is behind can disagree with reality on the hosts. This is
   guidance; the code does not say how much loss it tolerates.

Whatever you choose:

- Rehearse a failover on a staging control plane and watch respirate and
  monitor reconnect without restarting.
- Take backups regardless of replication; replication copies mistakes.
  See [Backup and restore](backup-and-restore.md#control-plane-database).
- Do not run the control plane's own processes on the database's
  failure domain only. If the processes and the database fail together,
  nothing is left to repair.
- Do not store the only copy of `CLOVER_COLUMN_ENCRYPTION_KEY` with the
  database backups. A backup restored without the key has unreadable
  secrets.

## What breaks when the database is down

All the control plane's state is in the database, so every process
depends on it. By component, from the code:

| Component | While the database is unreachable |
| --- | --- |
| Console and API (`web`) | Requests that read or write the database fail with an error page or a 5xx response. Sessions are cookies, but signing in, and nearly every page, needs the database |
| `respirate` | Strands stop advancing: no virtual machine is created, started, stopped or deleted, no resource converges, no certificate is issued or renewed, no scheduled maintenance runs. The process keeps retrying and resumes by itself when the database returns |
| `monitor` | Health checks and metrics export stop. It retries the same way. No new pages are raised |
| Running workloads | Virtual machines and customer PostgreSQL servers keep running on their hosts; the data plane does not talk to the database |
| Failover of customer PostgreSQL | Does not happen. The decision to promote a standby is made by a strand in respirate (`prog/postgres/postgres_server_nexus.rb`), so an outage of the control-plane database during a customer primary's failure leaves that database down until the control plane is back |
| The heartbeat | Not sent, since it is sent from respirate after it checks the database. If you page on a missing heartbeat, the outage pages you |
| Incident paging | New pages are rows in the database, so they cannot be raised either. Do not rely on the control plane to tell you that its own database is down: monitor it from outside, see [Monitoring and on-call](monitoring-and-on-call.md) |
| Virtual machines calling `/runtime` | Fail, as the endpoint needs the database |

A short outage, seconds to a few minutes, is absorbed: strands have
deadlines of minutes to hours, and the ones that miss them raise pages
that resolve themselves on recovery. After a long outage, expect a burst
of deadline pages as strands that were waiting come back late.

## Source

- `db.rb` (connection setup, per-process URLs, pools, IAM variants)
- `bin/rake-task-runner:30-90` (migrations, the `_password` role),
  `demo/init_db.sh`, `demo/docker-compose.yml`
- `migrate/ph/20230315_tables.rb`, `migrate/20250716_admin_accounts.rb`
- `scheduling/dispatcher.rb:36-66,194-204`, `bin/monitor`, `bin/respirate`
- `prog/postgres/postgres_server_nexus.rb:790` (failover trigger),
  `prog/heartbeat.rb`
- `.github/actions/setup-clover/setup-postgres.sh`
