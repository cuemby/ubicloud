# Production install

This page describes how to run the control plane in production: what
runs, what it needs from its environment, which settings you must
provide, and what to do on first start. It does not cover hosts or
regions (see [Region bring-up](region-bring-up.md)) or the database in
depth (see [Control-plane database](control-plane-database.md)).

Nothing on this page was tried against real hardware. Where a statement
is inferred from the code rather than observed, it says so. Each page in
this set ends with the source files its claims come from.

## What runs

The control plane is one Ruby application, started as four kinds of
process from the same code. `Procfile` lists them:

| Process | Command | What it does |
| --- | --- | --- |
| `web` | `bundle exec puma -C puma_config.rb` | The console, the API, the admin site and the `/runtime` endpoint that GitHub Actions runner virtual machines call. Listens on `0.0.0.0:$PORT` (default 3000), 15 threads per Puma worker, plain HTTP |
| `respirate` | `bin/restarter bin/respirate` | Runs the strands: every provisioning, reconfiguration and cleanup step of every resource. Nothing is created, changed or deleted in your cloud while it is down |
| `aws-instance-terminator` | `bin/aws-instance-terminator` | Terminates AWS instances of deleted virtual machines, in batches. Only useful with AWS locations; `respirate` does this work if the process isn't running, up to 30 seconds later |
| `monitor` | `bin/monitor` | Checks the health of hosts, virtual machines, PostgreSQL servers and other resources over SSH, raises pages, and exports metrics |

They share one PostgreSQL database and no other state. There is no
queue, cache or file store to run beside them. Hosts, virtual machines
and the service virtual machines of a region are reached over SSH from
`respirate` and `monitor`, so those two processes need network access to
them; see [Hardening](hardening.md#network-exposure).

The `Dockerfile` builds an Alpine image that runs as the unprivileged
user `ubicloud`, sets `RACK_ENV=production` and `PORT=3000`, and starts
`foreman start`, which runs all of them from the `Procfile` in
one container. That is the layout the demo setup uses and is enough to
start with. To scale the processes separately, run the same image with a
different command per process:

```sh
bundle exec puma -C puma_config.rb      # web
bin/respirate                           # respirate; add a number to partition
bin/monitor                             # monitor; add a number to partition
bin/aws-instance-terminator             # only with AWS locations; run one
```

Things to know about the main processes:

- **Web.** Puma runs in cluster mode only when `WEB_CONCURRENCY` is set,
  and production should set it: the connection and API metric reporters
  start only in that mode (`config.ru`). `puma_config.rb` retires and
  restarts workers on a schedule (`PUMA_WORKER_REFRESH_DEADLINE`), which
  is expected behaviour. Puma has no TLS configured; terminate TLS in
  front of it.
- **Respirate.** One process is enough to start. To run several, give
  each a partition number from 1 to 256, as an argument, from
  `DYNO=respirate.N`, or from `K8S_POD_INDEX` (zero-based, so the
  partition is the index plus one). The processes divide the strands
  between them and re-divide when one disappears. `bin/restarter` starts
  `bin/respirate` again, after a short random pause, if it exits soon
  after starting. Once the restarter itself has been up longer than
  `RESTART_MINIMUM_TIME_ALIVE` seconds (default 3600) when the child
  exits, it exits too, so that your supervisor restarts the whole thing.
- **Monitor.** Partition numbers run from 1 to 8 and default to 1.
  Several monitors divide the monitored resources the same way.

The heartbeat described in
[Monitoring and on-call](monitoring-and-on-call.md#heartbeat) recognises
the two processes by a database `application_name` ending in
`/respirate` or `/monitor`. The application does not set that name
itself; it is inferred that the PostgreSQL driver fills it in from the
script path, so start them as `bin/respirate` and `bin/monitor` as above,
and check `pg_stat_activity` before relying on the heartbeat.

## Settings

Every setting is an environment variable. `config.rb` defines each one
as `Config.<name>`, with the variable name in upper case. A setting is
one of:

- *mandatory*: the process fails at start if the variable is absent;
- *optional*: absent means the feature is off;
- *default*: absent means the default in `config.rb`.

Settings are read once, when a process starts. Changing one means
restarting the processes that use it. Secrets marked "cleared" below are
deleted from the Ruby process's `ENV` after they are read, so programs
the application starts do not inherit them (`clear: true` in
`lib/casting_config_helpers.rb`). That does not hide them from the
place you store them, or from anyone who can read the process's initial
environment: treat the container definition or secret manager as the
secret's home.

Booleans are true only for the exact text `true`. Lists are comma
separated. Identifiers of service projects are UUIDs.

A `.env.rb` file in the application directory, if present, is also
loaded by `config.rb`. Use the environment instead in production; there
is nothing to gain from a file in the image.

### Required

| Variable | Config name | Meaning |
| --- | --- | --- |
| `RACK_ENV` | `rack_env` | Set to `production`. Production turns on core-class freezing, the production mail driver and stricter checks, for example boot images without a checksum are refused |
| `CLOVER_DATABASE_URL` | `clover_database_url` | Connection URL of the control-plane database, for example `postgres://db.internal/clover?user=clover&password=...`. Cleared |
| `CLOVER_COLUMN_ENCRYPTION_KEY` | `clover_column_encryption_key` | Base64 of 32 random bytes. Encrypts sensitive columns in the database: host SSH private keys, administrator passwords of service resources, certificate keys and more. Cleared |
| `CLOVER_SESSION_SECRET` | `clover_session_secret` | Base64 of 64 random bytes. Signs and encrypts the console and admin site sessions, and keys the hashing of passwords and of authentication tokens. Cleared |

Generate the two keys the way `demo/generate_env` does:

```sh
head -c 32 /dev/urandom | base64   # CLOVER_COLUMN_ENCRYPTION_KEY
head -c 64 /dev/urandom | base64   # CLOVER_SESSION_SECRET
```

Losing the encryption key makes every encrypted column unreadable, and
the control plane can then no longer log in to its hosts. Back it up
separately from the database. Changing the session secret on a live
installation has consequences described under
[Hardening](hardening.md#secrets-and-key-rotation).

### Address and mail

| Variable | Default | Meaning |
| --- | --- | --- |
| `BASE_URL` | `http://localhost:9292` | Public URL of the console, with scheme. Used in emails, OpenID Connect callbacks and to derive the cookie domain. Set it to your real HTTPS URL |
| `ADMIN_URL` | `http://admin.localhost:9292` | URL of the admin site. Its host name must start with `admin.` |
| `IP_FROM_HEADER` | unset | Name of a request header, such as `X-Forwarded-For`, to read the client address from when a proxy is in front. Set it only to a header your proxy sets and overwrites. See [Proxy in front of the web process](#proxy-in-front-of-the-web-process) |
| `MAIL_DRIVER` | `smtp` in production | `smtp`, `logger` or `test`. Keep `smtp` |
| `MAIL_FROM` | none in production | Sender address. Mail cannot be sent without it |
| `SMTP_HOSTNAME`, `SMTP_PORT` (587), `SMTP_TLS` (`true`) | | Mail server. See [External services](external-services.md#smtp) |
| `SMTP_USER`, `SMTP_PASSWORD` | unset | Mail server login. Cleared |

The web process chooses between the console, the API and the admin site
by the host name of the request: a host name that starts with `api.` is the API, one
that starts with `admin.` is the admin site, and any other host is the
console. Requests to `/runtime` on the console host come from GitHub Actions
runner virtual machines, which present a token signed with
`CLOVER_RUNTIME_TOKEN_SECRET` (only needed for that feature). So your DNS and proxy need names of the form `<console host>`,
`api.<console host>` and `admin.<console host>`, all reaching the `web`
process with the `Host` header intact. Some other headers count more than
`Host`, so your proxy must also
[drop or overwrite those](#proxy-in-front-of-the-web-process). `production_check` shows the API
host is chosen this way. The API name is not set by a variable; it is
`api.` plus the console host (`clover.rb`).

Branding, billing and locations have their own settings, described in
[Branding](branding.md), [Billing](billing.md) and
[Locations](locations.md). Several defaults in `config.rb` name the
upstream project's managed service, for example `MINIO_HOST_NAME`,
`PARSEABLE_HOST_NAME`, `VICTORIA_METRICS_HOST_NAME`,
`POSTGRES_SERVICE_HOSTNAME`, `POSTGRES_SERVICE_HOSTNAME_V3`,
`INFERENCE_DNS_ZONE`, `SUPPORT_EMAIL` and `SOURCE_CODE_URL`. Override
every one that your installation uses. The service names among them are
required as soon as you set your own brand.

### Proxy in front of the web process

The web process believes the forwarding headers of every request, because
it expects a proxy to have set them. If your proxy passes on the ones a
visitor sent, the visitor chooses the site: a request for the console's
name with `X-Forwarded-Host: admin.<console host>` gets the admin site,
even if the proxy blocks the admin name. So make the proxy drop or
overwrite these on every request:

| Header | What it changes | At the proxy |
| --- | --- | --- |
| `Forwarded` | Its `host` chooses the site, before `X-Forwarded-Host` and `Host`. Its `for` is the client address, before `X-Forwarded-For`. Its `proto` works like `X-Forwarded-Proto` | Drop |
| `X-Forwarded-Host` | Chooses the site, before `Host`. In a list, the last name counts | Drop, or overwrite with the host name the proxy checked |
| `X-Forwarded-Proto` | The scheme in the callback address of GitHub and Google sign-in | Overwrite with `https` |
| `X-Forwarded-Scheme`, `X-Forwarded-Ssl` | The same as `X-Forwarded-Proto` | Drop |
| `X-Forwarded-For` | The client address in the web log and the audit logs | Overwrite with the address of the connection; do not append to it |

`IP_FROM_HEADER` changes only where the client address comes from, not how
the site is chosen:

- Unset, the address comes from `Forwarded` or `X-Forwarded-For` if the
  proxy connects from a loopback or private address. In a list, the last
  address that is not itself private counts.
- Set, the whole value of that header is used as it is, before
  `Forwarded`. A request without the header is treated as if the setting
  were unset.

The same headers written with underscores, such as `X_Forwarded_Host`,
count too if the proxy passes them on and the usual spelling is absent.
nginx drops them by default. With a proxy that does not, such as HAProxy,
drop them as well.

For nginx, in each `server` block that leads to the web process:

```nginx
proxy_set_header Host $host;
proxy_set_header Forwarded "";
proxy_set_header X-Forwarded-Host "";
proxy_set_header X-Forwarded-Scheme "";
proxy_set_header X-Forwarded-Ssl "";
proxy_set_header X-Forwarded-Proto https;
proxy_set_header X-Forwarded-For $remote_addr;
```

A `location` with a `proxy_set_header` of its own inherits none of these;
repeat them there.

To check, ask the console's public name for the admin site:

```sh
curl -s -H 'Forwarded: host=admin.console.example.com' \
  -H 'X-Forwarded-Host: admin.console.example.com' \
  -H 'X_Forwarded_Host: admin.console.example.com' \
  https://console.example.com/login | grep '<title>'
```

The answer must be the console's login page, `<title>Ubicloud - Login</title>`
(with your `PRODUCT_NAME`), or nothing if your proxy refuses such requests.
`<title>Ubicloud Admin - Login</title>` means that a header gets through.

### Database connection and pools

| Variable | Default | Meaning |
| --- | --- | --- |
| `CLOVER_DATABASE_URL_WEB`, `_RESPIRATE`, `_MONITOR` | `CLOVER_DATABASE_URL` | Separate URL per process type, for example to connect each as its own role or through its own pooler. Cleared |
| `DB_POOL` | 5 | Connections per process. The process uses at most this number minus one. Per-process overrides: `DB_POOL_WEB`, `DB_POOL_RESPIRATE`, `DB_POOL_MONITOR` |
| `DATABASE_TIMEOUT` | 10 | Seconds to wait for a free connection. Overrides: `DATABASE_TIMEOUT_WEB`, `_RESPIRATE`, `_MONITOR` |
| `CLOVER_DATABASE_ROOT_CERTS` | unset | PEM text of the CA that signed the database's certificate. Written to `var/ca_bundles/db_ca_bundle.crt` at start |
| `DATABASE_LOGGER_LEVEL` | unset | Log level for database queries, such as `info`. Very verbose |
| `CLOVER_DATABASE_RDS_IAM_AUTH_ENABLED`, `CLOVER_DATABASE_GCP_IAM_AUTH_ENABLED` | `false` | Authenticate with a cloud IAM token instead of a password |

Pool sizing matters; see [Sizing guidance](#sizing-guidance). More in
[Control-plane database](control-plane-database.md).

### Hosts and providers

| Variable | Meaning |
| --- | --- |
| `HETZNER_USER`, `HETZNER_PASSWORD`, `HETZNER_CONNECTION_STRING` | Hetzner Robot web service login and URL, for hosts rented from Hetzner. Cleared |
| `LEASEWEB_API_KEY`, `LEASEWEB_EU_API_KEY`, `LEASEWEB_CONNECTION_STRING` | Leaseweb API keys and URL. Cleared |
| `HETZNER_SSH_PRIVATE_KEY`, `HETZNER_SSH_PRIVATE_KEY_PASSPHRASE`, `HETZNER_SSH_PUBLIC_KEY` | The key pair of the `root` account on a freshly installed host. The control plane logs in with it once, to install its own per-host key. Despite the name it is used for the setup of any host, whatever the provider. Cleared |
| `OPERATOR_SSH_PUBLIC_KEYS` | Extra public keys, one per line, added to the host's authorized keys during setup |
| `CONTROL_PLANE_OUTBOUND_CIDRS` | Addresses the control plane's SSH connections come from, default `0.0.0.0/0,::/0`. Used to build firewall rules of service virtual machines (SSH only from these) |
| `ALLOW_UNSPREAD_SERVERS` | Default `false` in production. When `false`, replicas of DNS, PostgreSQL and metrics servers must be on different hosts. See [Region bring-up](region-bring-up.md#spread-rules) |

Everything else about providers is in [Region bring-up](region-bring-up.md).

### Service projects

A region runs shared services, such as DNS servers and the metrics
database, as virtual machines in ordinary projects owned by your
operators. The control plane finds them through these settings, all
UUIDs of existing projects:

`DNS_SERVICE_PROJECT_ID`, `MINIO_SERVICE_PROJECT_ID`,
`POSTGRES_SERVICE_PROJECT_ID`, `POSTGRES_INGRESS_SERVICE_PROJECT_ID`,
`VICTORIA_METRICS_SERVICE_PROJECT_ID`,
`MONITORING_SERVICE_PROJECT_ID`, `PARSEABLE_SERVICE_PROJECT_ID`,
`CONTROL_PLANE_METRICS_SERVICE_PROJECT_ID`,
`API_METRICS_SERVICE_PROJECT_ID`, `ROLLOUTS_PROJECT_ID`, and the ones for
GitHub runners, Kubernetes, load balancers, virtual machine names, machine
images and inference endpoints. `region-bring-up.md` says which you need
and how to create them. None is required to start the control plane.

### Other settings

[External services](external-services.md) covers ACME, S3-compatible
buckets, incident paging, the heartbeat URL, Stripe and the GitHub App.
[Monitoring and on-call](monitoring-and-on-call.md) covers the metrics
reporters. `STAGING=true` marks a staging control plane ([Upgrades](upgrades.md#before-you-start)).
`MANAGED_SERVICE`, `IS_E2E` and the `E2E_*` variables belong to the
upstream project's own operations and tests; leave them unset.

## First start

Do these in order, once.

1. **Create the database and roles.** Follow
   [Control-plane database](control-plane-database.md#setup). The
   installation needs the extensions `citext` and `btree_gist` and two
   roles: the login role named in `CLOVER_DATABASE_URL` (the demo uses
   `clover`) and a second role named like it with `_password` added
   (`clover_password`).
2. **Set the required settings** above and, at least, `BASE_URL`,
   `ADMIN_URL`, `MAIL_FROM` and `SMTP_HOSTNAME`.
3. **Run the migrations**, from the application directory or a
   container of the image, with the settings in the environment:

   ```sh
   bundle exec rake prod_up
   ```

   This runs `bin/rake-task-runner migrate "" 0` with `RACK_ENV=production`.
   It applies the migrations in `migrate/`, then the separate set in
   `migrate/ph/`, which it runs connected as the `<user>_password` role.
   That role owns the tables and functions that hold password hashes; the
   main role can only insert, update and delete hashes and call the
   functions that check them, never read a hash (`migrate/ph/20230315_tables.rb`).
   The task reaches the second role with the same connection options as
   the first, with only the user name changed, so `clover_password` must
   accept the same password and be reachable from where you run the task.
   The demo's `init_db.sh` gives both roles the same password and grants
   both `CREATE` on the `public` schema before the first migration; do
   the same. The task skips the second set once the password-hash tables
   exist, so later runs touch only the main role.
4. **Start the processes.** `web` should answer on its port; `respirate`
   and `monitor` log in JSON to standard output and keep running.
5. **Create the first administrator.** The admin site has no sign-up. Run
   once, with the same settings:

   ```sh
   bundle exec rake 'create_prod_admin_account[you@example.com]'
   ```

   It prints a generated password once; it is not stored anywhere in
   clear text. Open `ADMIN_URL`, log in, and register a security key when
   asked: the admin site requires WebAuthn two-factor authentication in
   production (`clover_admin.rb`). The task refuses to run from a Pry
   console in production, because the console would log the password.
6. **Hide locations you do not have.** The migrations create the public
   locations of the upstream managed service. Hide them until you have
   hosts there: [Locations](locations.md#hiding-seeded-locations).
7. **Create an account in the console** at `BASE_URL`. By default
   anyone can: set `CLOVER_ALLOW_ACCOUNT_CREATION=false` to close
   registration. In production, account verification by email is on, so
   the mail settings must work first.

The console then runs but cannot create a virtual machine until a region
has hosts: continue with [Region bring-up](region-bring-up.md).

## Ruby console

Some tasks in this guide are run in `bin/pry`, a Ruby console with the
control plane's code loaded. In a container of the image, start it from the
application directory `/app`, with the settings in the environment:

```sh
bundle exec ruby --enable-frozen-string-literal bin/pry
```

Running `bin/pry` directly fails there: its first line needs `env -S`, which
the `env` of Alpine does not have. Plain `ruby`, without `bundle exec`, does
not work either.

In production, the console refuses to start until its audit log is set up;
see [Hardening](hardening.md#audit-logs).

## Sizing guidance

These numbers are starting points derived from the defaults in the code,
not measurements. Watch the metrics described in
[Monitoring and on-call](monitoring-and-on-call.md) and adjust.

- **Database connections.** With the default `DB_POOL=5`, respirate
  runs three strand threads, not the eight `DISPATCHER_MAX_THREADS`
  allows: it needs a connection for the scan thread, one more when
  partitioned, one more when its metrics reporter is on, and one is held
  back (`scheduling/dispatcher.rb`). To use all eight, set
  `DB_POOL_RESPIRATE` to at least `DISPATCHER_MAX_THREADS` plus 3 or 4.
  Web runs 15 threads per Puma worker against a pool of `DB_POOL_WEB - 1`;
  raise `DB_POOL_WEB` toward the thread count if requests wait for a
  connection (`DATABASE_TIMEOUT_WEB` is how long they wait).
  Monitor runs up to `MAX_HEALTH_MONITOR_THREADS` (default 32) checks at
  once; its pool is separate (`DB_POOL_MONITOR`).
- **Processes.** One respirate and one monitor are enough to begin. Add
  respirate partitions when strands wait: the metric
  `respirate_current_strand_delay_seconds` and the pages in
  [Monitoring and on-call](monitoring-and-on-call.md) show it. Run at
  least two of each in production so that a restart does not pause the
  cloud; the processes re-divide the work among themselves.
- **Web.** Start with `WEB_CONCURRENCY=2` and two or more containers
  behind a load balancer. Puma workers are restarted on a schedule
  (`PumaWorkerRefresher` in `puma_config.rb`), so expect workers to
  come and go.
- **Database.** The control-plane database is small. Its size is driven by
  the number of resources, strands and, mostly, log-like tables; see
  [Backup and restore](backup-and-restore.md). Give it fast storage and
  keep it in the same network as the processes: every strand step is a
  database round trip.

## Source

- `Dockerfile`, `Procfile`, `puma_config.rb`, `config.ru`,
  `bin/restarter`, `bin/respirate`, `bin/monitor`, `bin/pry`,
  `bin/production_check`
- `config.rb`, `lib/casting_config_helpers.rb`, `db.rb`
- `clover.rb:169-184` (client address, host routing), `clover_admin.rb:341-440` (admin
  site sign-in), `clover_admin.rb:166-175` (admin account creation)
- `Rakefile:57-70`, `bin/rake-task-runner:30-90`, `demo/init_db.sh`
- `scheduling/dispatcher.rb:44-66` (pool limits)
- `migrate/ph/20230315_tables.rb`
- The headers in
  [Proxy in front of the web process](#proxy-in-front-of-the-web-process)
  were tried on a local web process, directly and behind nginx and HAProxy;
  the rules are in `Rack::Request` and Roda's `host_routing` and
  `ip_from_header` plugins
