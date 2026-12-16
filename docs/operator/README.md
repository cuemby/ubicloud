# Operator documentation

This guide is for people who run their own Ubicloud control plane: a local
lab, a staging setup, or a production deployment. It complements the
[developer notes](../../DEVELOPERS.md), which cover working on the code, and
the [user documentation](https://www.ubicloud.com/docs), which covers using
a running cloud.

## Written

- [Local lab](local-lab.md): run the control plane on one machine with
  Docker Compose, billing off, and an `OVERRIDE_DIR` loaded.
- [Keeping a fork in sync with upstream](upstream-sync.md): CI on
  GitHub-hosted runners and a weekly merge of upstream `main`.
- [Branding](branding.md): the settings for the product name, support
  address, links, logos, colour and source code link.
- [Billing](billing.md): billing rates, invoice issuers and VAT, the
  invoice PDF, the monthly invoicing job, Stripe, and turning billing
  off.
- [Locations](locations.md): adding locations, the PostgreSQL and
  Kubernetes locations, managed services without public IPv4 addresses,
  hiding the seeded locations, and rollout stages.
- [Production install](production-install.md): the web, respirate and
  monitor processes, required settings, first migration and first
  administrator, and sizing guidance.
- [Control-plane database](control-plane-database.md): PostgreSQL
  requirements, the password role, connection settings, high availability
  options and what breaks when the database is down.
- [Region bring-up](region-bring-up.md): host requirements, providers,
  adding a location and hosts, the per-region service projects, and spread
  rules.
- [Boot images](boot-images.md): building the PostgreSQL image, copying the
  Ubuntu images, and registering your own image versions.
- [Postgres ingress](postgres-ingress.md): letting clients without IPv6
  connect to PostgreSQL databases through the hosts' IPv4 addresses.
- [External services](external-services.md): DNS zones, ACME, SMTP,
  S3-compatible buckets, incident paging and heartbeat, Stripe and the
  GitHub App.
- [Monitoring and on-call](monitoring-and-on-call.md): logs, pages,
  heartbeat and metrics, what to alert on, and starter runbooks.
- [Upgrades](upgrades.md): deploying a control-plane version, migrations,
  host software and boot image rollouts, and rollback limits.
- [Backup and restore](backup-and-restore.md): the control-plane database,
  customer PostgreSQL backups, and what is not backed up.
- [Hardening](hardening.md): network exposure, the admin site and its audit
  logs, secrets and rotation, database roles, host SSH access and security
  fixes.

## Not written yet

The topics below are planned. Each is a heading only for now.

### Architecture overview

### Configuration reference

### Customising behaviour with OVERRIDE_DIR
