# External services

Beyond its database and hosts, the control plane talks to a handful of
outside services: DNS, a certificate authority, a mail server,
S3-compatible object storage, an incident pager, and optionally Stripe
and a GitHub App. This page lists each one, what the control plane uses
it for, the settings, and what happens when it is missing.

Every setting is an environment variable, named as in `config.rb` with
upper-case letters. "Cleared" keys are deleted from `ENV` after they are
read; see [Production install](production-install.md#settings). Settings
are read once at process start, so restart the processes after changing
one. Nothing here was tried against live accounts.

## DNS zones

The control plane runs its own authoritative DNS servers (Knot, on
service virtual machines) and writes records to them: ACME challenge
records, names of customer virtual machines, PostgreSQL servers, load
balancers, Kubernetes clusters and the service resources. Creating the
servers and zones is in
[Region bring-up](region-bring-up.md#service-projects-and-services).
You also delegate each zone to the servers at your registrar or parent
zone; that part is outside the control plane.

| Setting | Default | Zone it names |
| --- | --- | --- |
| `POSTGRES_SERVICE_HOSTNAME_V3` | `pg.ubicloud.app` | Parent name of customer PostgreSQL host names with the current naming scheme. The location's `dns_suffix`, when set, goes in front |
| `POSTGRES_SERVICE_HOSTNAME` | `postgres.ubicloud.com` | The same, for resources created with the older scheme |
| `POSTGRES_HOSTNAME_VERSION_DEFAULT` | `v3` | Which of the two new PostgreSQL resources use |
| `LOAD_BALANCER_SERVICE_HOSTNAME`, `_V2` | unset | Load balancer names (`_V2` defaults to the first) |
| `VM_SERVICE_HOSTNAME` | unset | Virtual machine names; see [below](#names-of-virtual-machines) |
| `KUBERNETES_SERVICE_HOSTNAME`, `_V2` | unset | Kubernetes cluster names. Nodes join a cluster by its name, so clusters need this zone or that of the load balancers |
| `MINIO_HOST_NAME`, `VICTORIA_METRICS_HOST_NAME`, `PARSEABLE_HOST_NAME` | `minio.ubicloud.com`, `metrics.ubicloud.com`, `logs.ubicloud.com` | Names of the service clusters. A zone with exactly this name in the service's project makes the service register itself and get a publicly trusted certificate |
| `INFERENCE_DNS_ZONE` | `ai.ubicloud.com` | Inference endpoints. Without your own brand, leave alone unless you run them; with it, set it even if you don't |

The defaults are names the upstream project controls. A control
plane that leaves them as they are will try to use names it does not own.
With [its own brand](branding.md#service-names), a control plane refuses
to start until all the names that have a default are set, even those of
services you don't run. Without one, set every name you use.
For each name you use, create the zone in the matching service project
(`DNS_SERVICE_PROJECT_ID`, `POSTGRES_SERVICE_PROJECT_ID`,
`MINIO_SERVICE_PROJECT_ID`, and so on).

Without a zone, most things still work by address: PostgreSQL customers
get the server's address as their host, IPv4 if it has one
(`PostgresResource#hostname`),
and the service clusters use certificates from their own private
authority. What does need a zone is Kubernetes clusters, whose nodes join by
name, and anything signed by a public CA: see
[ACME certificates](#acme-certificates).

### Names of virtual machines

With `VM_SERVICE_HOSTNAME` set, for example to `vm.example.com`, each
customer virtual machine is called `<name>.<id>.vm.example.com`. The API,
`ubi vm show` and the console show the name, and the console uses it in
the SSH command. It is off by default.

To turn it on, create a zone with exactly that name in the project named
by `VM_SERVICE_PROJECT_ID`, then set both and restart the processes. The
names are shown as soon as the first one is set, whether or not the zone
exists.

- The control plane adds an AAAA record, and an A record if the machine
  has a public IPv4 address, when the machine is ready. It updates them
  when the machine is renamed or gets a new IPv6 address, and deletes them
  with the machine.
- Machines that are already running get their records when you run this
  once in [`bin/pry`](production-install.md#ruby-console):
  `Vm.exclude(provisioned_at: nil).all(&:rewrite_dns_records)`
- Moving a machine to another host gives it a new ID, and so a new name.
- The records are public: anyone who knows the name of a machine can look
  up its addresses.
- Machines in the service projects, such as PostgreSQL servers and GitHub
  Actions runners, don't get a name.

## ACME certificates

The control plane requests certificates by the ACME protocol for the
names it creates in its own zones: service clusters (when the zone
exists), customer PostgreSQL servers and load balancers. It proves control
of a name by writing a `_acme-challenge` TXT record into the zone through
its DNS servers, waits for every DNS server to serve the record, then asks
the CA to validate. It uses the DNS challenge only, so the zone must be
served by the control plane's DNS servers
(`prog/vnet/cert_nexus.rb`).

| Setting | Default | Meaning |
| --- | --- | --- |
| `ACME_EMAIL` | unset | Contact address of the ACME account. Also decides whether the service clusters ask for public certificates: without it they use their own private authority |
| `ACME_DIRECTORY` | `https://acme.zerossl.com/v2/DV90` | URL of the ACME directory of the certificate authority |
| `ACME_EAB_KID`, `ACME_EAB_HMAC_KEY` | unset, cleared | External account binding credentials, for a CA that requires them. Set both, or leave both unset |

Things to know, from the code:

- Each certificate, and each retry of one, creates its own new ACME
  account (`new_account` in `CertNexus#start`). Check your CA's limit
  on accounts and orders before issuing many.
- The external account binding is sent only when `ACME_EAB_KID` is set.
  Test your CA against a staging control plane first.
- Let's Encrypt needs no external account binding: set `ACME_DIRECTORY` to
  `https://acme-v02.api.letsencrypt.org/directory`, set `ACME_EMAIL`, and
  leave the two `ACME_EAB_` settings unset. Two of its
  [rate limits](https://letsencrypt.org/docs/rate-limits/) matter here:
  10 new accounts in 3 hours from one IP address, so about 10 certificates
  and retries together, and 50 certificates in 7 days for one registered
  domain, counted over all accounts and all names below that domain.
- ACME accounts and orders belong to the authority that made them. Before
  you change `ACME_DIRECTORY`, also from a staging to a production
  directory, delete the databases, load balancers and other resources with
  certificates from the old one, and wait until their certificates are gone
  from the `cert` table.
- Otherwise a certificate of the old authority gets stuck when it is
  deleted or replaced later. To free it, set `ACME_DIRECTORY` back to the
  old directory and restart the control plane processes until it is gone;
  the deletion is retried by itself. Create nothing that needs a
  certificate in that time.
- Requests time out at 5 seconds to connect and 10 to read, with retries
  for bad nonces. A stuck order is restarted after 15 minutes, up to the
  number of times the caller allows, and raises a page when its deadline
  passes. Cause and cure are in [Monitoring and on-call](monitoring-and-on-call.md#starter-runbooks).
- The default directory is that of one particular CA. It is a default,
  not a recommendation; set `ACME_DIRECTORY` to the authority you use.

## SMTP

Account verification, password reset, project invitations, usage and
billing notices and PostgreSQL notices are sent as mail. In
production, `MAIL_DRIVER` defaults to `smtp`.

| Setting | Default | Meaning |
| --- | --- | --- |
| `MAIL_FROM` | none in production | The sender address. Set it: without it mail has no sender |
| `SMTP_HOSTNAME` | unset | Mail server |
| `SMTP_PORT` | 587 | Port |
| `SMTP_TLS` | `true` | Use STARTTLS |
| `SMTP_USER`, `SMTP_PASSWORD` | unset, cleared | Login, using PLAIN authentication |
| `MAIL_DRIVER` | `smtp` | Also `logger` (write the mail to the log, which is what every other environment does) and `test` |
| `POSTGRES_NOTIFICATION_EMAIL` | unset | Blind-copied on the notices sent to customers about their PostgreSQL databases (`model/postgres/postgres_resource.rb`) |
| `INVALID_VAT_NOTIFICATION_EMAIL` | unset | Receives notices from the VAT number check (`prog/validate_vat.rb`) |

Verification mail is required to sign in in production, so SMTP must work
before the first customer registers. There is no setting for an SMTP
authentication method other than PLAIN, nor a retry queue beyond what the
sending code does; check delivery in the mail server's own logs.
The sender's domain needs the usual SPF, DKIM and DMARC records at your
DNS host; the control plane does not manage them.

## S3-compatible buckets

Several features keep objects in S3-compatible storage. Each has its own
bucket and credentials, so you can use one provider or several. The
control plane never creates these buckets for you, with one exception:
the per-database buckets in the MinIO clusters it runs itself.

| Purpose | Settings | If missing |
| --- | --- | --- |
| **Boot images**: every operating system image hosts download, in production | `UBICLOUD_IMAGES_R2_BUCKET_NAME`, `UBICLOUD_IMAGES_R2_ENDPOINT`, `UBICLOUD_IMAGES_R2_ACCESS_KEY`, `UBICLOUD_IMAGES_R2_SECRET_KEY` (cleared) | Hosts cannot download images in production; host setup stalls. Details below |
| Boot images, outside production | `UBICLOUD_IMAGES_BUCKET_NAME` (default `ubicloud-images`), `UBICLOUD_IMAGES_BLOB_STORAGE_ENDPOINT`, `_ACCESS_KEY`, `_SECRET_KEY`, `_CERTS` | Used only when `RACK_ENV` is not `production`, for image families that are not on public mirrors |
| **Invoice PDFs** | `INVOICES_BUCKET_NAME` (default `ubicloud-invoices`), `INVOICES_BLOB_STORAGE_ENDPOINT`, `_ACCESS_KEY`, `_SECRET_KEY` (cleared) | Invoices cannot be stored or downloaded. Only relevant with billing on; see [Billing](billing.md) |
| **Archive of deleted records** | `DELETED_RECORD_ARCHIVE_BUCKET`, `_ENDPOINT`, `_ACCESS_KEY`, `_SECRET_KEY` (cleared), `DELETED_RECORD_ARCHIVE_WINDOW_SECONDS` (600) | See below |
| **Console audit trail** | `PRY_AUDIT_BUCKET`, `PRY_AUDIT_REGION`, `PRY_AUDIT_ENDPOINT`, `PRY_AUDIT_ACCESS_KEY`, `PRY_AUDIT_SECRET_KEY` (cleared), `PRY_AUDIT_RETENTION_YEARS` (6) | `bin/pry` refuses to start in production without this bucket or `OTEL_EXPORTER_OTLP_ENDPOINT`. See [Hardening](hardening.md#audit-logs) |
| GitHub Actions cache | `GITHUB_CACHE_BLOB_STORAGE_ENDPOINT`, `_REGION`, `_ACCESS_KEY`, `_SECRET_KEY`, `_ACCOUNT_ID`, `_API_KEY`, `GITHUB_CACHE_BLOB_STORAGE_USE_ACCOUNT_TOKEN` | Only for the runners feature; not covered here |
| Machine images | none: a `MachineImageStore` row for each project and location, with the endpoint, region, bucket and keys | Machine images cannot be created. The endpoint needs a DNS name, see below |
| Customer PostgreSQL backups | none: the control plane's own MinIO cluster in each location | See [Backup and restore](backup-and-restore.md#customer-postgresql-databases) |

The endpoint of a machine image store must have a DNS name if it is only
reachable over IPv6: the control plane's S3 library can't use a bare IPv6
address such as `http://[2001:db8::1]:9000`. With one, images can be made but
never deleted.

Each bucket of a machine image store also needs a DNS name of its own. Hosts
write images to `<bucket>.<endpoint host>`, so for the bucket `images` at
`https://store.example.com`, the name `images.store.example.com` must resolve
to the store, and an HTTPS certificate must be valid for it. Large providers
do this for you. With your own MinIO, add the DNS record and set
`MINIO_DOMAIN` to the endpoint's host name, or it takes the bucket's name for
a part of the object's key.

### Boot images

In production the control plane builds a presigned, one-hour download
URL for each image from the R2-style settings above, even for Ubuntu and
Debian images that outside production come straight from the
distribution's public mirror. The object key is
`<image name>-<architecture>-<version>.<suffix>`, where the suffix is
`img` for Ubuntu, `qcow2` for AlmaLinux and `raw` for the rest (AI model
images have no architecture part). The set of image names and versions the
control plane will accept, with a SHA-256 for each, is
`BOOT_IMAGE_SHA256` in `prog/download_boot_image.rb`, plus the versions in
the file `BOOT_IMAGES_FILE` names, if it is set; any other version is
refused in production. So an operator has to put those exact files, with
those names, in a bucket they run, and set the four settings, before any
host can be set up. [Boot images](boot-images.md) describes how to build or
copy the images, upload them and register your own versions. The settings
are named for Cloudflare R2, but the client is a generic S3 client with
region `auto`.

`VmHost#download_boot_image(name, version:, custom_url:)` is the escape
hatch: it takes any URL, but the SHA-256 for that name and version must
still be in the table.

### Deleted records

Rows destroyed through the resource model code are first copied to the
`deleted_record` table (`lib/resource_methods.rb`), in daily partitions. With `DELETED_RECORD_ARCHIVE_BUCKET` set,
respirate writes each closed day to that bucket as compressed files
(`date=<day>/<from>-<to>.csv.gz`), verifies the row count against the
partition, pages on a mismatch, and then drops partitions older than 35
days. **Without the bucket, nothing drops old partitions in production**:
the code drops unarchived partitions only in development
(`prog/deleted_record_archiver.rb`, `drop_unarchived?`). The table, and
therefore the control-plane database, then grows without a bound. Either
configure the archive or plan to prune it yourself. The same prog also
needs the partitions that `DeletedRecordPartitioner` keeps ahead of time;
it pages when fewer than seven days remain.

## Incident paging and the heartbeat

The control plane raises a *page* when something needs an operator: a
workflow missed its deadline, a host is unreachable, a backup is missing.
A page is a row in the `page` table with a severity (`info`, `warning`,
`error`, `critical`), a tag that identifies the problem, and a link to its
admin site page. Whether a page also notifies someone depends on these
settings (`model/page.rb`):

| Setting | Meaning |
| --- | --- |
| `PAGERDUTY_KEY` | Events API v2 integration key (cleared). When set, pages are triggered and resolved there, keyed by a hash of the tag |
| `PAGERDUTY_LOG_LINK` | Optional URL template containing `<ubid>`. Each related resource gets a "View ... Logs" link built from it |
| `INCIDENTIO_KEY`, `INCIDENTIO_ALERT_SOURCE_CONFIG_ID` | An HTTP alert source of a different incident service. Used only if `PAGERDUTY_KEY` is unset |
| (neither) | Pages are written to the log as `page triggered` and `page resolved`, and stay visible in the admin site |

Both services are examples of what the code can call, not endorsements;
a different service can be put behind either integration, or you can
alert on the log lines or database. Pages are deduplicated by tag, so a
recurring problem updates the open page; pages raised for related
resources within 15 minutes are grouped, and only the first of a group
triggers a notification unless a later one is more severe
(`Prog::PageNexus.assemble`). Operators can snooze a page from the admin
site (`/snoozed-pages`), up to two days.

`HEARTBEAT_URL`: when set, respirate sends a `GET` to it every ten
seconds, but only while `pg_stat_activity` shows both a respirate and a
monitor connection (`prog/heartbeat.rb`). It is a dead-man's switch: use
a service that alerts when the pings stop. See
[Monitoring and on-call](monitoring-and-on-call.md#heartbeat).

## Stripe

`STRIPE_SECRET_KEY` turns billing on and is the only Stripe setting. The
rest, rates, invoice issuers, the monthly invoicing job and turning it off
again, is on the [Billing](billing.md) page. The admin site's prepayment
feature uses a fixed Stripe payment link id written into
`clover_admin.rb` (`PREPAYMENT_PAYMENT_LINK_ID`). It is inferred that the
id belongs to the upstream project's Stripe account, so it will not work
with yours; do not use that feature without changing it.

## GitHub App

Used only for the GitHub Actions runner service and for signing in with
GitHub. Leave all unset to run without them.

| Setting | Meaning |
| --- | --- |
| `GITHUB_APP_NAME`, `GITHUB_APP_ID`, `GITHUB_APP_CLIENT_ID` | Identity of the App you register |
| `GITHUB_APP_CLIENT_SECRET`, `GITHUB_APP_PRIVATE_KEY`, `GITHUB_APP_WEBHOOK_SECRET` | Secrets of the App (cleared). The webhook secret signs requests to `POST /webhook/github` on the console host; the control plane checks the HMAC-SHA256 signature |
| `OMNIAUTH_GITHUB_ID`, `OMNIAUTH_GITHUB_SECRET`, `OMNIAUTH_GOOGLE_ID`, `OMNIAUTH_GOOGLE_SECRET` | OAuth logins for the console (cleared) |
| `CLOUDFLARE_TURNSTILE_SITE_KEY`, `CLOUDFLARE_TURNSTILE_SECRET_KEY` | A challenge on the sign-up form, when the site key is set |

Setting `GITHUB_APP_ID` also starts a repeating job in respirate that
redelivers failed webhooks (`bin/respirate`). The runner service itself
needs more settings, from `GITHUB_RUNNER_SERVICE_PROJECT_ID` onward in
`config.rb`; it is not covered by these pages.

## Source

- `config.rb` (all settings above)
- `prog/vnet/cert_nexus.rb`, `model/cert.rb`
- `loader.rb:188-208` (mail), `lib/email_renderer.rb`
- `prog/download_boot_image.rb:38-90,332-363`, `model/vm_host.rb`
- `prog/deleted_record_archiver.rb`, `prog/deleted_record_partitioner.rb`,
  `model/deleted_record.rb`
- `model/invoice.rb:455-485`, `bin/pry:1-12`
- `model/page.rb:1-100,150-160`, `prog/page_nexus.rb`, `prog/heartbeat.rb`
- `routes/webhook/github.rb`, `clover.rb:595-603,617-621,1160`
- `model/postgres/postgres_resource.rb:105-135`
