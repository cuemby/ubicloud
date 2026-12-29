# Backup and restore

This page lists what holds state in your cloud, what the control plane
backs up for you, what you must back up yourself, and what has no backup
at all. Read the last section first if you are deciding what to promise
customers.

Nothing here was tried against real hardware. A restore procedure you
have not rehearsed is not a backup: do the drills below before you rely
on any of this.

## State inventory

| What | Where it lives | Who backs it up |
| --- | --- | --- |
| Control-plane database | Your PostgreSQL | **You** |
| Control-plane settings and secrets, including `CLOVER_COLUMN_ENCRYPTION_KEY` and `CLOVER_SESSION_SECRET` | Your secret store or deployment files | **You** |
| Customer PostgreSQL databases: base backups and write-ahead log | A MinIO cluster in the same location, per database a bucket named after the database's backup timeline | The control plane takes them; **you** must keep the MinIO cluster itself safe |
| Customer virtual machine disks | The local disks of the host that runs the virtual machine | **No one**. See below |
| MinIO, VictoriaMetrics, Parseable, DNS servers | Service virtual machines in your regions | Not backed up. Metrics and logs are rebuilt by collection; the DNS zone content lives in the control-plane database, which is where DNS servers are inferred to be rebuilt from |
| Boot image bucket | Your object storage | **You**, for the [images you built](boot-images.md#build-the-postgresql-image). Unchanged copies of distribution images can be fetched again from their upstream mirrors, while those keep the release |
| Boot images file, if `BOOT_IMAGES_FILE` is set | Your deployment files | **You** |
| Invoice PDFs | Your object storage, if billing is on | **You** |
| Archive of deleted records | Your object storage, if configured | **You**; see [External services](external-services.md#deleted-records) |
| Console audit trail | Your object storage, if `PRY_AUDIT_BUCKET` is set | Write-once by design: S3 Object Lock in compliance mode (`bin/pry`) |

## Control-plane database

Everything the control plane knows about your cloud is in this database:
see [Control-plane database](control-plane-database.md). Replication is
not a backup. Take both.

### What to take

- Logical dumps (`pg_dump`) are simple, restore on any compatible server,
  and are enough for a database of this kind, but they are a snapshot:
  you lose everything since the last dump.
- A base backup plus continuous archiving of the write-ahead log (or your
  managed service's point-in-time recovery) lets you restore to the
  moment before a mistake. Prefer this once you have customers.
- Keep backups outside the failure domain of the database, in another
  location or account, encrypted, and with a retention that outlasts the
  time it takes you to notice a problem.

Back up the **settings and secrets** with the same care and in a
different place from the database backups. In particular:

- `CLOVER_COLUMN_ENCRYPTION_KEY`. Without it, the encrypted columns in a
  restored database cannot be read. Those include the SSH keys the control
  plane uses to log in to every host. A restored database and a lost key
  mean a cloud you can no longer manage, only rebuild. If you use
  `KMS_DECRYPT_CLOVER_COLUMN_ENCRYPTION_KEY_WITH_ARN` or the GCP variant,
  the variable holds the key encrypted by that key service; keep the KMS
  key and its policy as well.
- `CLOVER_SESSION_SECRET`. Losing it logs everyone out, and, as the
  password hashing uses it, probably makes existing passwords unusable
  (see [Hardening](hardening.md#secrets-and-key-rotation)).
- Provider and service credentials: they are replaceable, but slowly.

Some large tables are of no use in a restored copy but a large share of the
size: see the note on `deleted_record` in
[External services](external-services.md#deleted-records).

### Restore drill

Practise this at least once before launch and then on a schedule.

1. **Isolate the copy.** A restored control plane holds the same host
   SSH keys, provider credentials and payment keys as the real one, so a
   running `respirate` or `monitor` in the copy would act on your real
   hosts, send real mail and charge real customers, at the same time as
   the original. Run the drill where the copy cannot reach the hosts, the
   provider APIs, the mail server, the paging service or Stripe, and in
   the copy's environment set `MAIL_DRIVER=logger`, unset
   `STRIPE_SECRET_KEY`, `PAGERDUTY_KEY`, `INCIDENTIO_KEY`,
   `HEARTBEAT_URL` and the provider credentials. This is guidance from how
   the control plane is built, not a tested procedure.
2. Restore the backup to a new PostgreSQL server of the same major
   version, with the `citext` and `btree_gist` extensions and the two
   roles of [Control-plane database](control-plane-database.md#setup).
   A dump needs the extensions created first; a physical restore carries
   them.
3. Start `web` with the copy's `CLOVER_DATABASE_URL`, the **backed up**
   `CLOVER_COLUMN_ENCRYPTION_KEY` and `CLOVER_SESSION_SECRET`. Do not
   start `respirate` or `monitor` in an isolated copy unless the copy is
   fully cut off from the outside.
4. Run `bundle exec rake prod_up` with the code version that matches the
   backup. It should report nothing to do; if it applies migrations, the
   backup was taken before the last deployed migration.
5. Check: sign in to the admin site; open a host and a virtual machine in
   the admin site; in [`bin/pry`](production-install.md#ruby-console),
   read an encrypted value
   (`Sshable.first.raw_private_key_1` returns a key, not an error). The
   last check proves the key you saved matches the data.
6. Time it, and write the time and the steps down. That is your recovery
   time.

To really restore the production control plane after a loss, the same
steps apply with the real network and `respirate` and `monitor` started
last, once `web` is healthy. Expect a burst of deadline pages from strands
that were waiting. Anything that changed on hosts after the backup, such
as a virtual machine created or deleted, is not in the restored database
and will disagree with reality; plan for a manual reconciliation of the
window.

## Customer PostgreSQL databases

Managed PostgreSQL databases on bare metal back up to a MinIO cluster in
their own location, using WAL-G. This is what the control plane does,
from `model/postgres/postgres_timeline.rb` and
`prog/postgres/postgres_timeline_nexus.rb`:

- Each database has a *timeline* object, and each timeline gets a bucket
  in the location's MinIO cluster, named by the timeline's id.
- A full backup is taken on a schedule: every `backup_period_hours`, one
  of 6, 8, 12, 24, 48, 72 or 168, default 24. Optionally it starts at a
  fixed hour of the day (`backup_window_start_at`, 0 to 23). The write-ahead
  log is archived continuously.
- Backups are kept `backup_retention_days`, from 1 to 35, default 7. The
  bucket's lifecycle rule expires objects after the retention plus the
  backup period rounded up to days.
- A missing backup raises the `MissingBackup` page. A large
  write-ahead-log backlog raises "archival backlog high".
- To restore, a customer (or you) restores *to a new database*: the console
  or API creates a new resource whose parent is the original, with a target
  time inside the available range (`earliest_restore_time` to now). The
  original is untouched (`routes/project/location/postgres.rb`, "restore").
  The new server takes its data from the backups and replays log up to the
  target. Several failures page; see
  [Monitoring and on-call](monitoring-and-on-call.md#customer-postgresql).
- Standby servers (one or two, by the database's high-availability
  setting) protect against loss of a host. They are not a backup: a
  mistaken `DROP TABLE` replicates.

What you must do for this to hold:

- **Have a MinIO cluster in every location that offers PostgreSQL**,
  created as in [Region bring-up](region-bring-up.md#service-projects-and-services).
  Without one, no backup is taken and nothing pages about it.
- **Give the cluster redundancy.** `server_count`, `drive_count` and
  `pool_count` are what you ask for when you create it, and the code only
  requires each to be at least one per pool. Everything a single-server
  cluster holds is on one host. MinIO itself needs several drives to
  protect objects against drive loss (as a rule, at least four per pool);
  this is a property of MinIO, not checked by the control plane. The code
  does not place the cluster's servers on different hosts, as it does for
  DNS or metrics, so check where they landed.
- **Watch its disk.** There is no page for MinIO disk usage.
- **Rehearse a restore** into a new database from a customer-sized
  database, and time it. Also try a restore to a time in the middle of
  your retention window, not only the latest.
- If a location's MinIO cluster is lost, every database in that location
  loses its backups. New backups start from the next scheduled one; the
  databases still run. Make sure that you notice and take a base backup
  soon after you replace the cluster.

## What is not backed up

**Virtual machine disks are not replicated or backed up by the control
plane.** A virtual machine's volumes live on the local storage of the host
that runs it (`prog/learn_storage.rb`, `model/vm_storage_volume.rb`). The
code has no replication of those volumes between hosts and no scheduled
snapshot; the only host-to-host movement found is a manual move of a
stopped machine's or detachable volume's data
(`prog/storage/remote_storage_server`) and capturing a stopped machine's
single volume as a *machine image* into an object-storage bucket
(`prog/machine_image/version_metal_nexus.rb`). This was found by reading
the code, not by testing it, and a feature added later may change it.

Therefore:

- **If a host is lost, the disks of every virtual machine on it are
  lost.** A host that fails and comes back with its disks intact brings the
  machines back (`start_after_host_reboot`); a host that is lost for good,
  or whose disks fail, does not.
- Say so to your customers, and tell them to keep their own backups or
  replicate at the application level. Managed PostgreSQL gets standbys on
  other hosts and backups; a plain virtual machine does not.
- Local volumes are encrypted with per-volume keys that the control plane
  keeps in its database (`storage_kek_rotation_interval_days` rotates the
  key-encryption keys). Without the control-plane database and its
  encryption key, even a surviving disk cannot be read.
- Service virtual machines (MinIO, DNS, metrics) are in the same position.
  MinIO's own erasure coding is what protects its data; DNS and metrics
  can be rebuilt.

Also not backed up by the control plane: the settings and secrets in your
deployment, the object-storage buckets in
[External services](external-services.md#s3-compatible-buckets) (except
what you copy yourself), and your DNS registrar's delegation records.

## Source

- `model/postgres/postgres_timeline.rb`, `model/postgres/metal/postgres_timeline.rb`,
  `prog/postgres/postgres_timeline_nexus.rb`,
  `migrate/20260313_add_backup_period_hours.rb`,
  `migrate/20261202_add_backup_schedule_to_postgres_timeline.rb`
- `routes/project/location/postgres.rb:490-530` (restore)
- `lib/validation.rb:101-110` (MinIO size checks), `prog/minio/*.rb`
- `prog/learn_storage.rb`, `model/vm_storage_volume.rb`,
  `prog/storage/remote_storage_server/nexus.rb`,
  `prog/machine_image/version_metal_nexus.rb`,
  `model/machine_image/machine_image_store.rb`
- `model/strand.rb` and `prog/vm/host_nexus.rb` (`start_after_host_reboot`)
- `config.rb` (`kms_decrypt_clover_column_encryption_key_with_*`,
  `storage_kek_rotation_interval_days`), `model.rb:19-27`,
  `bin/pry`
