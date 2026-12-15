# Monitoring and on-call

This page describes what the control plane tells you about its own
health and about your cloud's, what to alert on, and a starter list of
runbooks for the pages it raises. It is generic: the control plane has
paging integrations (see [External services](external-services.md#incident-paging-and-the-heartbeat)),
but your on-call tooling is your choice.

Nothing here was run against a live installation. The runbooks tell you
what a page means, from the code that raises it, and where to look. The
actions are cautious starting points; a runbook of your own will refine
them after your first incidents.

## What the control plane emits

### Logs

All three processes write one JSON object per line to standard output
(through the `clog` library). Collect them. Useful keys, by message:

| Key or message | Meaning |
| --- | --- |
| `strand_error` ("exception terminates strand run") | A strand step raised. Includes the strand's ubid, its `try` count and the exception |
| `strand_hopped`, `strand_exited`, `strand_finished` | Strand progress; chatty |
| `expired_deadline` | A strand missed a deadline that does not page |
| `page_triggered`, `page_resolved` | Pages, when no paging service is configured |
| `pulse_check_stuck` | A monitor check did not finish in time (120 seconds for health checks, 100 for metric exports) |
| `heartbeat_missing`, "heartbeat request timed out" | The heartbeat conditions below |
| `route exception` | The web process failed a request |
| `restarter` | Start, exit and shutdown of `bin/restarter` |
| `*_connection_checkout_metrics` | Database connection pool use per process type, every 20 seconds at most |

Search for `strand_error` and `route exception` first when something
fails and no page explains it.

### Pages

A page is a row in the `page` table, raised when an operator should look
(`Prog::PageNexus.assemble`). It has a severity (`info`, `warning`,
`error`, `critical`; the code mostly uses `error`, the default, and
`warning`), a tag identifying the problem, a summary, and details. Pages:

- are visible under "Page" in the admin site's model list, and at
  `/model/Page/<ubid>`, which every notification links to;
- deduplicate by tag, so a recurring problem updates the open page rather
  than opening another;
- resolve themselves when the code that raised them sees the problem gone,
  so a page that disappears did not need you;
- are grouped when they concern the same host, resource or related
  objects within 15 minutes: only the first notifies, unless a later one
  is more severe;
- can be snoozed from the admin site for up to two days. A snoozed page
  stays open until the snooze ends even if the problem is fixed (the list
  is at `/snoozed-pages`);
- are kept for two weeks after they resolve.

Notifications go to the paging integration you configured, or only to the
log if none.

The most common cause of a page is a **deadline**. Most multi-step
workflows register one with `register_deadline`: provisioning a virtual
machine ten minutes, setting up a host up to four hours, and so on. If the
strand has not reached the named label by then, a page is raised with a
summary like `<ubid> did not <what> within deadline! <prog>.<label> did not
reach <label> on time`, with details of the subject (host, location,
virtual machine size, PostgreSQL role, and so on).

### Heartbeat

With `HEARTBEAT_URL` set, respirate requests that URL every ten seconds,
but only if the database shows connections from both a monitor and a
respirate process. If either is missing it logs
`heartbeat_missing` with the missing one and sends nothing
(`prog/heartbeat.rb`). So a missing heartbeat means one of: respirate is
down or stuck, monitor is down, the database is unreachable, or the
processes do not set the application name the check looks for (see
[Production install](production-install.md#what-runs)). Point it at a
service that alerts when requests stop arriving for, say, a minute. It
is the one signal that does not depend on the control plane being able
to raise a page.

### Metrics

Metrics are exported to a VictoriaMetrics server, which you create as a
service ([Region bring-up](region-bring-up.md#service-projects-and-services)):

- **Hosts and resources.** `monitor` scrapes the node exporter and
  other agents on hosts, PostgreSQL servers, MinIO, VictoriaMetrics and
  Kubernetes nodes over SSH, and forwards the samples to the metrics
  server (`lib/metrics_target_methods.rb`). It pages when a target stops
  collecting for five minutes or its backlog grows past five minutes.
- **The control plane itself.** Set `CONTROL_PLANE_METRICS_REPORT_ENABLED=true`
  and `CONTROL_PLANE_METRICS_SERVICE_PROJECT_ID` to a project that has a
  VictoriaMetrics resource (or set `VICTORIA_METRICS_ENDPOINT_OVERRIDE` to
  any VictoriaMetrics URL). Respirate (every 30 seconds) and monitor
  then report the series in the table below.
- **The API.** `API_METRICS_REPORT_ENABLED=true` with
  `API_METRICS_SERVICE_PROJECT_ID` reports `http_request_duration_seconds`
  from the web process. It works only with `WEB_CONCURRENCY` set.
- **Host packet loss.** Hosts probe each other. The check reads
  `host_packet_loss_probe_sent_total` and `..._lost_total` from the server
  named by `MONITORING_SERVICE_PROJECT_ID`, and pages when a host's loss
  is at least `HOST_PACKET_LOSS_PAGE_PERCENT` (default 0.1%) over
  `HOST_PACKET_LOSS_WINDOW_MINUTES` (60), ignoring host pairs with fewer
  than `HOST_PACKET_LOSS_MIN_PAIR_SENT_PER_HOUR` (5000) probes per hour.
  It resolves below `HOST_PACKET_LOSS_RESOLVE_PERCENT` (0.05%).

Control-plane series (`lib/control_plane_metrics.rb`):

| Series | Type | Use |
| --- | --- | --- |
| `respirate_current_strand_delay_seconds` | gauge | How late the oldest due strand is. Rising means respirate is saturated or stuck |
| `respirate_strand_delay_seconds` | histogram | The delay by stage: `scan`, `queue`, `lease`, `total` |
| `respirate_queue_size`, `respirate_available_workers` | gauge | Work waiting, free threads |
| `respirate_dispatches_total` | counter | Strands dispatched, by whether the lease was acquired and whether the lease had expired |
| `strand_run_duration_seconds`, `strand_label_duration_seconds` | histogram | Step runtime and time in a label, by prog and label |
| `ssh_connect_duration_seconds`, `ssh_command_duration_seconds` | histogram | SSH cost and failures by `outcome` |
| `monitor_pulse_duration_seconds` | histogram | Health check runtime by resource type |
| `monitor_resources`, `monitor_queue_length`, `monitor_idle_workers`, `monitor_active_threads`, `monitor_threads_waiting_for_db` | gauge | Monitor load and database waits |
| `metrics_export_duration_seconds`, `metrics_export_resources` | histogram, gauge | Metric export |
| `vm_provision_duration_seconds` | histogram | Time to allocate and provision a virtual machine |

The respirate check itself, `Prog::CheckRespirateDelay`, treats a total
strand delay above 20 seconds as "delayed" and gives itself five minutes
to recover before it pages.

## What to alert on

An ordering that costs little and catches most things:

1. **From outside the control plane**, because it cannot report its own
   death:
   - the console and API answer over HTTPS (`production_check` and the
     code suggest that `POST /login` on the API host without valid
     credentials answers 401, and the console's login page answers
     without authentication; there is no dedicated health route that was
     found in the code);
   - the heartbeat arrives;
   - the control-plane database is up, has free disk, and its replica
     lag is within your limit;
   - TLS certificates of `BASE_URL`, `ADMIN_URL` and the API host are not
     near expiry (the control plane does not manage these).
2. **Every open page of severity `error` or higher** that is not
   snoozed, through your paging integration. Add `warning` pages to a
   queue or chat, not to a phone.
3. **Respirate delay**: `respirate_current_strand_delay_seconds` above 20
   for several minutes. Capacity problem, or a database problem.
4. **Strand failures**: a growing number of `strand_error` log lines, and
   the admin site's "Strands with try >= 10" list that is not empty for
   long.
5. **Database connection waits**: `monitor_threads_waiting_for_db`, and
   the `*_connection_checkout_metrics` log lines, show that a pool is too
   small. See [Production install](production-install.md#sizing-guidance).
6. **Capacity**: the page `No capacity left at <location> for <family>`
   means virtual machines are queued. Also watch free disk and hugepages
   per host in the admin site's host usage page.
7. **Backups**: any `MissingBackup` page, and the age of the newest
   backup in each MinIO cluster. See
   [Backup and restore](backup-and-restore.md).
8. **Disk of the service virtual machines**: MinIO and VictoriaMetrics.
   The code pages for VictoriaMetrics data disk usage and for PostgreSQL
   data and root disks; it does not page on MinIO disk usage that
   was found, so alert on that yourself.
9. **The size of `deleted_record`** if you did not configure its archive
   (see [External services](external-services.md#deleted-records)).

## Starter runbooks

Each entry is a page you may see, its tag (the first part of the page's
tag, which you can search for in the admin site), what raises it, and a
first step. "Look at" means the admin site's page for the object's ubid,
`/model/<Class>/<ubid>`. Where the cure is unknown, the entry says to
read the strand and escalate to someone who can read the code; this
list covers what the code makes plain.

### Control plane

- **`Deadline` ("did not ... within deadline")** — a workflow is late.
  Look at the strand named in the page (its `label`, `try` and
  `exitval`) and at its subject. Search the log for `strand_error` with
  that ubid: a failing step prints the exception. If the subject is a
  host that has been rebooted or is unreachable, treat it as a host
  problem. If the strand is simply waiting on a service (a certificate, a
  DNS record, a download), check that service. The page resolves when the
  strand reaches its target.
- **`Clover500`** — an unexpected exception handled the web request.
  Severity `warning`. The page carries the exception class, request method
  and path. Look in the logs for `route exception`.
- **`DeletedRecordArchiveMismatch`**, "deleted_record ... has only N days of
  partitions left" — the archive or the partition maintenance has stopped;
  the database will fill. Check that the archive bucket settings and
  credentials work, then that respirate is running.
- **`SshableHostKeyUpdate`** — "No matching existing host keys": a host
  presented host keys that match none the control plane stored. Possible
  causes are a reinstalled host or an attacker. Verify out of band before
  doing anything.

### Hosts

- **`SshableUnreachable`** — the control plane could not open an SSH
  session to a host or PostgreSQL server for 5 minutes. Check that the
  machine is up and that your firewall allows SSH from where respirate
  and monitor run. For a host in the middle of a reboot the page is
  suppressed. If the machine has a provider API, a hardware reset exists
  but is only run automatically for a draining host with no virtual
  machines.
- **`UnreachableIpAddresses`** — after five tries, some of the addresses
  the host would hand to virtual machines do not respond. Look at the page
  details for the addresses; usually routing at the provider.
- **`HostPacketLoss`** — packet loss between hosts in a data center
  above the threshold. The details list the hosts and their loss. Check
  the provider's network status; this is rarely a control-plane fault.
- **`VmHostKernelTainted`**, **`VmHostDnsEgress`** — a host's kernel
  reports a taint flag (an oops, for example), or the host cannot reach DNS
  over IPv4 or IPv6. Drain the host if virtual machines are affected:
  allocation state `draining` stops new placements (admin site, host
  object).
- **`PacketLossProbeFailed`**, checksum guard and veth GRO setup failures,
  **`NdpProxyNoNet6`** — an optional host component could not be set up.
  The host keeps working; read the strand for the error.
- **Last boot id differs** — the host rebooted without the control plane
  asking; its virtual machines are restarted for you.
- **"No capacity left at ..."** — a virtual machine request is queued
  because no host in the location, of the family and architecture, can
  take it. Add a host or free capacity. The page lists queued virtual
  machines.

### Services in a region

- **DNS: "DNS VM unreachable during configuration"**
  (`DnsServerVmConfigure`) — a Knot virtual machine could not be
  reconfigured. Check the virtual machine and its host. Zones keep being
  served from the other server while one is down; with one server, DNS is
  down.
- **"PostgreSQL DNS record lookup failure"**, **"VictoriaMetrics DNS
  record lookup failure"** — a record the control plane wrote is not
  served by its own DNS servers. Look at the DNS servers first.
- **"Cert not available after cert_renewed semaphore set for ..."** — a
  renewed certificate was expected and is missing. Look at the
  certificate's strand and at ACME settings and DNS
  ([External services](external-services.md#acme-certificates)).
- **VictoriaMetrics data disk is N% full** — grow its storage or lower its
  retention.
- **"is not collecting metrics"**, **"metrics backlog high"** — a host or
  server's metric collector is stuck or the metrics server is down. If the
  metrics server is down, every target pages; fix that first.

### Customer PostgreSQL

- **`MissingBackup`** ("Missing backup at ...") — no recent backup for
  a database's timeline. Check the region's MinIO cluster is up and
  reachable, has disk, and the credentials are valid.
- **"archival backlog high"**, **"WAL archive backfill after failover
  failed"** — write-ahead log is not reaching storage; the server's disk
  fills. Same checks as above; if the disk is above 85% the severity is
  `error`.
- **`PGReplicaLagHigh`**, **`PGDiskUsageHigh`**, **`PGRootDiskUsageHigh`**,
  **`PGStorageAutoScale...`** — replica lag, or disk usage, on one
  database; storage auto-scaling that cannot continue because of the
  maximum size or the project's quota. The page names the database.
- **`PostgresUpgradeFailed`**, **`PostgresReindexFailed`** — a customer
  upgrade or reindex failed; the second may leave the primary locked out
  (the summary says). Do not retry blindly; read the strand.
- **"initialize database from backup failed after 3 attempts"** — a
  restore or a new standby could not be built from backup. Check the
  backup is intact and the new server can reach the MinIO cluster.
- **"Postgres monitoring lost its database privileges"** — monitor can no
  longer read the database; the control plane tries to repair once and
  pages if it persists.

### Locations in cloud providers

- **`AwsAuthFailure`**, `AwsUnauthorizedOperation` — a location in AWS
  cannot read maintenance events with the credentials given. Bare metal
  regions do not see it.

## Source

- `model/page.rb`, `prog/page_nexus.rb`, `model/strand.rb:255-280`,
  `prog/base.rb:513-545`
- `clover.rb:300-330`, `lib/monitorable_resource.rb:170-200`,
  `lib/metrics_target_methods.rb`, `lib/control_plane_metrics.rb`,
  `lib/metrics_reporter.rb`, `lib/connection_checkout_telemetry.rb`
- `prog/heartbeat.rb`, `prog/check_respirate_delay.rb`,
  `prog/check_host_packet_loss.rb`, `prog/check_ip_reachability.rb`
- `bin/respirate`, `bin/monitor`, `bin/restarter`
- `model/vm_host.rb` (`check_pulse`), `model/sshable.rb:400-420`,
  `prog/vm/host_nexus.rb` (`available?`), `prog/vm/metal/nexus.rb:145`
- `model/postgres/postgres_server.rb`, `prog/postgres/*.rb`,
  `prog/dns_zone/dns_server_nexus.rb`, `prog/location_nexus.rb`
- `views/admin/index.erb` (admin tools), `clover_admin.rb:513-515`
  (snooze limit)
