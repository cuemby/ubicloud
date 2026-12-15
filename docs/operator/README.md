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
  Kubernetes locations, hiding the seeded locations, and rollout stages.

## Not written yet

The topics below are planned. Each is a heading only for now.

### Architecture overview

### Production deployment

### Configuration reference

### Database setup and migrations

### Adding hosts and providers

### Customising behaviour with OVERRIDE_DIR

### Upgrades

### Backups and recovery

### Monitoring and alerting

### Security hardening
