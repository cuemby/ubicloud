# Upgrades

An upgrade has up to three parts, which you do in this order: the
control plane (the application and its database schema), then the
software on the hosts (called rhizome), then the operating system images
that virtual machines boot from. This page explains each, how to stage
them, and what you cannot undo.

The upstream project publishes no releases or tags: every change, security
fixes included, lands on `main`. How a fork brings those changes in, and
how its checks run before they land, is in
[Keeping a fork in sync with upstream](upstream-sync.md); this page picks
up once you have a commit you want to deploy.

Nothing here was tried against real hardware. Where the repository does
not say what is safe, the text calls it guidance.

## Before you start

1. **Read what changed.** List the files the new commit changes in the
   directories that affect a running installation:

   ```sh
   git diff --stat <deployed-commit> <new-commit> -- migrate rhizome config.rb config
   ```

   New files in `migrate/` change the schema. Changes under `rhizome/`
   need a host-software rollout. New lines in `config.rb` are new
   settings; see whether their defaults suit you, because defaults can
   name the upstream project's services (see
   [Production install](production-install.md#address-and-mail)).
   Changes to `BOOT_IMAGE_SHA256` in `prog/download_boot_image.rb` add or
   change boot image versions.
2. **Take a database backup** and note its identifier, as described in
   [Backup and restore](backup-and-restore.md#control-plane-database).
   It is the only dependable way back; see
   [Rollback limits](#rollback-limits).
3. **Run the same commit on a staging control plane first**, with its own
   database restored from a recent backup. `STAGING=true`
   marks it as staging: it changes the prompt of `bin/pry` and stops the
   control plane sending customers the PostgreSQL failover notifications
   (`bin/pry`, `PostgresResource#send_failover_notification`). A staging
   control plane with no hosts tests the migrations and the application,
   but not the host software.
4. **Check that nothing is in flight that you care about.** The admin site's
   strand lists show running workflows; the pages list shows open problems.
   Upgrading with open pages is fine but makes it harder to tell old
   problems from new ones.

## Control-plane version

The control plane is stateless apart from its database, so an upgrade is
a new image, a migration and a restart.

1. **Build and publish the image** from your branch with the `Dockerfile`.
   The image contains the application, the `rhizome/` directory that is
   sent to hosts, and the Sequel schema caches in `cache/`. Those caches
   must match the schema the migrations produce; the fork's CI checks
   that regenerating them changes nothing (see
   [upstream-sync.md](upstream-sync.md#ci-on-github-hosted-runners)).
   If you add your own migrations, run `rake refresh_sequel_caches` and
   commit the result.
2. **Run the migrations** with the new image and the production settings:

   ```sh
   bundle exec rake prod_up
   ```

   It applies every migration in `migrate/` that the database does not
   have, then those in `migrate/ph/` if needed (see
   [Production install](production-install.md#first-start)). It refuses
   migration files dated more than five days in the future unless
   `VALIDATE_MIGRATION_DATES=false`. Migrations run as the database login
   role, so use a role that can alter the schema.

   Ordering is guidance, not something the repository states: the demo
   setup runs the migration to completion before starting the
   application (`demo/docker-compose.yml`, `db-migrator`), and the new
   code expects the new schema. For an installation with several
   processes, the conservative order is: stop `respirate` and `monitor`,
   migrate, start the new `respirate` and `monitor`, then roll the `web`
   containers one at a time. Whether the old and new versions can run
   side by side during a migration depends on the migration: read it, as
   in step 1 of [Before you start](#before-you-start).

   **If the upgrade contains `migrate/20261217_drop_spdk.rb`**, use that
   order: it and `migrate/20261218_drop_spdk_installation.rb` remove columns
   and a table that older versions still read. They delete the record of
   volumes on SPDK, the storage backend before ubiblk, and the new version
   can't run such volumes. So first check, on the old version, that both of
   these are 0:

   ```ruby
   DB[:spdk_installation].count
   DB[:vm_storage_volume].exclude(spdk_installation_id: nil).count
   ```

   If they aren't, don't upgrade yet. The old version can't move a volume to
   ubiblk, so replace the virtual machines that have one. Then remove SPDK
   from the hosts with the old version, which still has the code for it:

   ```ruby
   DB[:spdk_installation].select_map(:id).each { Prog::Storage::RemoveSpdk.assemble(it) }
   ```
3. **Restart the processes** on the new image. In a rolling restart:
   - `web`: replace containers one at a time behind the load balancer.
   - `respirate`: send `SIGTERM`. It stops taking new strands, waits up
     to two seconds for running ones and exits. Strands are leased
     for 120 seconds, so strands that were running when a process stopped
     are picked up by another process after the lease expires. Run at
     least two partitions so work continues meanwhile.
   - `monitor`: also `SIGTERM`; the remaining monitors re-divide the
     resources among themselves.
   `bin/restarter` starts a respirate process again if it exits soon
   after starting; if it exits after the restarter has run for an hour
   (`RESTART_MINIMUM_TIME_ALIVE`), the restarter exits too and your
   supervisor restarts it. Run under it, a `SIGTERM` goes to the child and
   the restarter then exits.
4. **Check** that `web` answers, that the heartbeat resumes, that pages
   did not multiply, and that `respirate_current_strand_delay_seconds`
   (if you collect it) returns to near zero. After a restart, expect a
   short burst of delay while strands that were waiting run.

   **If the upgrade changes `prog/vnet/metal/update_firewall_rules.rb`** so
   that the virtual machines of a load balancer accept the requests they
   pass on to each other, load balancers you already have keep losing
   requests in subnets with a strict firewall until the rules of their
   virtual machines are applied again. Once the new `respirate` runs, start
   this rollout in [`bin/pry`](production-install.md#ruby-console):

   ```ruby
   ids = LoadBalancerVm.select_map(:vm_id)
   Prog::RolloutSemaphore.assemble(semaphore: "update_firewall_rules", ids:, gap: 5, initial_gap: 5, wait: false, auto_exit: true) unless ids.empty?
   ```

   It raises the semaphore on one virtual machine at a time, five seconds
   apart, and doesn't wait for machines that are stopped: they apply the
   rules after their next start. The semaphore rollout on the admin site
   does the same with "Vm - update_firewall_rules", but for every virtual
   machine, not only those behind load balancers. It has no `initial_gap`:
   the first tenth of the machines, at least 2 and at most 15, are then five
   times the gap apart.

   **If the upgrade changes `prog/vnet/update_load_balancer_node.rb`**, load
   balancers you already have keep their old rules until they are updated for
   another reason. With the rules from before the chain `mark_load_balanced`,
   a connection through a strict firewall fails if its first packet is lost.
   Once the new `respirate` runs, update them all:

   ```ruby
   ids = LoadBalancer.select_map(:id)
   Prog::RolloutSemaphore.assemble(semaphore: "update_load_balancer", ids:, gap: 5, initial_gap: 5, wait: false, auto_exit: true) unless ids.empty?
   ```

   Open connections stay. Machines on a lost host get the rules when it is
   back.

   Before that version, a virtual machine that was removed from a load
   balancer could keep its rules: the port of the load balancer at the
   machine's own address still led to the others. The rollout doesn't reach
   these machines, because they are in no load balancer. This finds them and
   removes the rules:

   ```ruby
   Vm.exclude(vm_host_id: nil).exclude(id: LoadBalancerVm.select(:vm_id)).all do |vm|
     tables = vm.vm_host.sshable.cmd("sudo ip netns exec :name nft list tables", name: vm.inhost_name)
     next unless tables.include?("table inet nat")

     puts "removing the rules of #{vm.ubid}"
     Strand.create(prog: "Vnet::UpdateLoadBalancerNode", label: "remove_load_balancer", stack: [{subject_id: vm.id}])
   rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => ex
     puts "could not check #{vm.ubid}: #{ex.class}"
   end
   ```

   It opens a connection for every such machine, one after the other, and only
   reads until it finds one. A machine that it can't check has no network at
   the moment, for example because it wasn't started after a restart of its
   host, or its host can't be reached. The former has no rules left; run it
   again for the latter.

Settings read from the environment take effect at the restart. Changing
a setting without changing the image is the same procedure without the
migration.

## Host software (rhizome)

Rhizome is the part of the control plane that runs on hosts: the files
under `rhizome/`. They are bundled into the control plane's image, and
the control plane copies them to a host when it sets the host up. After
an upgrade changes anything under `rhizome/`, existing hosts keep running
the old version until a rollout installs the new one
(`Prog::InstallRhizome`, which also records a digest of the files it sent).

Start a rollout from the admin site's "Manage Rollouts" page, as an
administrator. The rollout for rhizome ("Deploy the latest rhizome code
to all hosts", `Prog::RolloutRhizome`) does this:

1. It picks one host, with free cores, hugepages, a free IPv4 address
   and the default boot image, from each location named in
   `ROLLOUT_RHIZOME_INITIAL_LOCATION_IDS`, and installs the new rhizome on
   it. The IPv4 address is not needed in a location that has
   [`service_vm_ipv4` off](locations.md#service-virtual-machines-without-ipv4).
2. It creates a small test virtual machine on each of those hosts, in the
   project named by `ROLLOUTS_PROJECT_ID`, logs in, installs a package and
   runs a command, then destroys the machine. **Create that project and
   set the setting first**; with it unset the rollout cannot create the
   virtual machines.
3. It then installs rhizome on every other host in the locations named in
   `ROLLOUT_STAGE_LOCATION_IDS`, one at a time with a pause between hosts
   (the "gap", 30 seconds by default), putting hosts that are
   `unavailable` last.
4. It waits for you to destroy the strand when done, unless "auto exit"
   was ticked.

Both settings are lists of location ids, set in
[Locations](locations.md#rollout-stages). **Hosts in a location that is
not in `ROLLOUT_STAGE_LOCATION_IDS` are never updated by a rollout**: add
every location you run. A strand can be paused, and rhizome installs on
PostgreSQL virtual machines are a different step: use the rollout for
"semaphores" with the class `PostgresServer` and the semaphore
`install_rhizome` (`Prog::RolloutSemaphore`).

Other rollouts on the same page, all of which start strands that you can
pause or destroy from the page:

| Rollout | Does |
| --- | --- |
| Boot image | See below |
| Semaphore | Raises one named semaphore on every resource of a class at once or at an interval: reconfigure DNS servers, refresh certificates, restart virtual machines, patch hosts and similar |
| Patch (`RolloutPatch`) | Installs operating system updates on chosen hosts, a few at a time; hosts are drained and rebooted as needed; can install a named custom kernel |
| SSH configuration (`RolloutSshdConfig`) | Re-applies the SSH server configuration to hosts |

Some changes need a step of their own on hosts you already have, after the
rhizome rollout. The [kernel TLS guard](hardening.md#kernel-tls-guard-on-hosts)
is one: raise the semaphore `enable_ktls_guard` on them.

Before a large rollout, try it on one host or location, by listing only
that location. Roll hosts out in an order that never takes every host that
holds a replica of something down at the same time.

### Machines that a host restart left half connected

Before `VmSetup#reconnect_netns` in `rhizome/host/lib/vm_setup.rb`, a host that
restarted twice in a row could start a virtual machine and then try to build
its network again. The machine runs and answers, but changes to its firewall
and load balancer no longer reach it, and its strand fails again and again in
`start_after_host_reboot` with `RTNETLINK answers: File exists`.

Roll out rhizome to the hosts. The strand then repairs the machine at its next
attempt, at most about ten minutes later, without stopping or disconnecting
it. **Don't restart such a machine to repair it**: that isn't needed.

To check a host for machines that are still in this state, run this on it as
`root`:

```sh
for dir in /vm/*; do
  vm=${dir##*/}
  pid=$(systemctl show -p MainPID --value "$vm")
  [ "$pid" = 0 ] || [ "/var/run/netns/$vm" -ef "/proc/$pid/ns/net" ] || echo "$vm"
done
```

It prints the names of the machines. If it still prints one after the rollout,
have the step run again, in
[`bin/pry`](production-install.md#ruby-console):

```ruby
Vm.exclude(vm_host_id: nil).all.find { it.inhost_name == "<name>" }.incr_start_after_host_reboot
```

For a machine that runs, the step only repairs the connection and then applies
the rules of its firewall and load balancer again.

## Boot images

Boot images are the operating system images that new virtual machines
(and service virtual machines) start from. Hosts download them from
object storage in production, as described in
[External services](external-services.md#boot-images). Two things make
them part of every upgrade:

- The table of images the code accepts (`BOOT_IMAGE_SHA256`) is part of
  the code. Merging upstream can add newer versions. Hosts set up later
  take the **highest version** in the table for each image name
  (`latest_boot_image_version`), so new hosts need that file in your
  bucket. Upload the new objects before you deploy the code that names them,
  or hosts you add will stall at the download. You can add versions of your
  own with `BOOT_IMAGES_FILE`; see [Boot images](boot-images.md).
- Existing hosts do not get new versions by themselves. The boot image
  rollout downloads one named image and version to hosts, a few at a time
  (`concurrency`), one location per stage in the order of
  `ROLLOUT_STAGE_LOCATION_IDS`. Options on the form: the image, version
  and architecture; which locations; concurrency; whether to skip hosts
  that run MinIO, a list of hosts to exclude, and whether
  to pause between stages.
  A failed download is retried and counted per host.

A **rollback** of a boot image rollout (the `rollback` semaphore on the
strand) cancels the downloads and removes the downloaded copies of that
version from the hosts the rollout touched. It does not change which
version existing or new virtual machines use. What it does to virtual
machines already created from the image was not checked; look at
`BootImage#remove_boot_image` before relying on it.

## Rollback limits

What can and cannot be undone:

- **The application.** Deploying the previous image is a plain
  redeploy, and works as long as the database schema is still
  compatible with that version. Schema changes in a migration are what
  break it.
- **The database schema.** `bin/rake-task-runner migrate <version> 0`
  migrates *down* to a Sequel migration version (the timestamp prefix of
  a file in `migrate/`), or `... migrate <path/to/migration.rb> 0` undoes
  one file. But 393 of the 588 migration files in this checkout have no
  `down` block. Sequel treats a missing `down` as empty, which marks the
  migration undone without undoing it; this is inferred from the library's
  behaviour and not tested. Treat a database backup taken before the
  migration as the rollback, and make the backup and a restore drill part
  of every upgrade.
- **Data the new version wrote.** Rolling back loses nothing the database
  holds, but resources the new version provisioned, hosts it changed and
  customer changes remain, and the old version may not understand them.
- **Rhizome.** Old rhizome can be reinstalled by deploying the old image
  and running the rhizome rollout again, since the files come from the
  image. Changes the newer rhizome made on the host (units, packages,
  configuration) are not reverted by the older one unless it happens to
  overwrite them. A rollout that ran on every host is not quickly
  reversed. This is inferred; not tested.
- **Boot images.** Downloaded files can be removed (the rollback above, or
  the admin site's "Remove Boot Images" page); a virtual machine already
  running from an image is not changed.
- **Secrets.** Rotating `CLOVER_COLUMN_ENCRYPTION_KEY` or
  `CLOVER_SESSION_SECRET` is not part of an upgrade and has no automatic
  path back; see [Hardening](hardening.md#secrets-and-key-rotation).

## A routine for each upgrade

1. Read the change (step 1 above); decide whether it needs a rollout.
2. Upload new boot image objects, if any.
3. Back up the database.
4. Deploy to staging; check migrations and the application.
5. Deploy to production: build, migrate, restart.
6. If `rhizome/` changed: rollout on a first location, watch, then the
   rest.
7. If new boot images were added: boot image rollout to the locations
   that need them.
8. Watch pages and the strand delay for a day.

## Source

- `Dockerfile`, `Procfile`, `bin/rake-task-runner:30-100`,
  `Rakefile:57-70`, `demo/docker-compose.yml`, `config.rb:126`
- `clover_admin.rb:1297-1302,1964-2035`, `views/admin/rollouts.erb`
- `prog/rollout_rhizome.rb`, `prog/rollout_boot_image.rb`,
  `prog/rollout_patch.rb`, `prog/rollout_semaphore.rb`,
  `prog/rollout_sshd_config.rb`, `prog/install_rhizome.rb`
- `prog/download_boot_image.rb:16-30,95-335`
- `bin/respirate`, `bin/restarter`, `bin/monitor`, `model/strand.rb:14`
- `migrate/` (counts of migrations without a `down` block were made with
  `grep -L "down do\|down {" migrate/*.rb`)
