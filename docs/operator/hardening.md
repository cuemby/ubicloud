# Hardening

This page lists what to restrict, rotate and watch on a production
control plane. It separates what the code enforces from what you have to
enforce around it. The code enforces less than you might assume in
several places, so read the "not enforced" notes.

Nothing here was tried against real hardware. Statements are from the
code, with the files named at the end, or marked as guidance.

## Network exposure

| Component | Listens on | Who should reach it |
| --- | --- | --- |
| `web` console and API | TCP `PORT` (3000), plain HTTP, all interfaces | Your TLS proxy or load balancer only. The proxy is the public endpoint |
| Admin site | The same port and process as the console | See [Admin site](#admin-site) |
| `respirate`, `monitor` | Nothing: no listening port | Make no inbound rule for them. They connect out, see below |
| Control-plane database | Your PostgreSQL port | The control plane's processes and your administrators' tools; nothing public |
| Hosts | SSH (22), whatever the control plane's firewall rules open for virtual machines, and any [forwarded ports](region-bring-up.md#forward-a-port) | SSH from the control plane's addresses and your operators only |
| Service virtual machines | Per service | See [Service virtual machines](#service-virtual-machines) |

The web process serves any request that reaches it, for any host name, and
picks console, API or admin site from the host name in the request's headers
(`clover.rb`). It has no TLS, no request rate limiting that was found, and no
allow list. Terminate TLS at your proxy, send `Host` through unchanged, and
[drop or overwrite the forwarding headers](production-install.md#proxy-in-front-of-the-web-process)
a visitor sends: `Forwarded` and `X-Forwarded-Host` count more than `Host`.
Cookies are marked `Secure` outside development, so they only work over HTTPS.

Outbound, the processes need: the database; SSH to every host and
service virtual machine; the provider APIs you use; the ACME directory;
your SMTP server; your object storage; the metrics server (port 8427 on
the VictoriaMetrics virtual machine); Stripe and GitHub if used; and
paging and heartbeat URLs. Restrict egress to those if your network can.
The console's pages load `jquery` and `dompurify` from `cdn.jsdelivr.net`
in users' browsers (the Content Security Policy in `clover.rb` allows it),
which matters if you run an isolated network.

`CONTROL_PLANE_OUTBOUND_CIDRS` (default `0.0.0.0/0,::/0`) is the list of
addresses the control plane's SSH connections come from. The code uses
it to restrict SSH on service virtual machines, so set it to the real
egress addresses of `respirate` and `monitor` before creating them.

### Service virtual machines

Service machines are ordinary virtual machines in a subnet with a
firewall, so their exposure depends on the firewall rules they get:

- A subnet created without an explicit firewall gets a default one that
  allows **all TCP and UDP ports from anywhere** (`prog/vnet/subnet_nexus.rb`,
  `allow_only_ssh` false). The MinIO cluster's subnet is created that way
  (`prog/minio/minio_cluster_nexus.rb`). After creating a MinIO cluster,
  look at the subnet's firewall in the admin site and restrict it to what
  the service needs, such as its S3 API port from your hosts and the
  control plane, and SSH from `CONTROL_PLANE_OUTBOUND_CIDRS`. I did not
  find where the code does that for MinIO itself.
- DNS server virtual machines are created with SSH open to the world
  unless you pass `restrict_ssh_to_control_plane: true` to
  `Prog::DnsZone::SetupDnsServerVm.assemble`. Pass it. Port 53 must stay
  open for UDP and TCP. This option opens it, but does not change the firewall
  of a `dns-<location>` subnet that already exists. On bare metal, earlier
  versions only opened port 22 there, so add the rules for port 53 yourself.
- The VictoriaMetrics resource sets its firewall to SSH from
  `CONTROL_PLANE_OUTBOUND_CIDRS` and port 8427 from anywhere
  (`VictoriaMetricsResource#set_firewall_rules`). The port is protected by
  the resource's username and password and by TLS, not by address.
- [Postgres ingress](postgres-ingress.md) virtual machines allow SSH from
  `CONTROL_PLANE_OUTBOUND_CIDRS`, ports 5432 and 6432 from any IPv4 address,
  and port 5434 from each other. The ingress itself enforces the firewall
  rules of each database.

## Admin site

The admin site can see and change nearly everything: it can suspend
accounts, reconfigure hosts, start rollouts, create hosts that wipe
their disks and read the details of any resource. Treat access to it as
equal to access to the whole cloud.

What the code enforces (`clover_admin.rb`):

- Separate accounts and sessions from customers, with a session cookie
  derived from `CLOVER_SESSION_SECRET` by a different label.
- No sign-up. Accounts exist only if an operator ran
  `rake 'create_prod_admin_account[login]'`, which prints a generated
  password. The password must be at least 16 characters when changed.
- Two-factor authentication by WebAuthn security key is required to reach
  anything after login, except in development with a debug setting and for
  logins through an OIDC provider.
- Login through an OIDC provider is off unless you set
  `CLOVER_ADMIN_OIDC_PROVIDER_ID` to the id of an `OidcProvider`. Members of
  `CLOVER_ADMIN_OIDC_GROUPS` then get full access, and members of
  `CLOVER_ADMIN_OIDC_VIEWER_GROUPS` can look but not change anything. The
  site doesn't ask them for a security key, so require a second factor in
  the provider.
- A strict Content Security Policy and `frame-ancestors none`.
- No account lockout, throttle or IP restriction. There is no `lockout`
  feature in the admin authentication setup, so a password can be
  guessed at network speed; the key requirement is the barrier after it.

What you should add:

- **Put the admin host behind a network boundary**: a VPN, a bastion, or
  an allow list at the proxy, for the `admin.` host name. Because the web
  process decides by the host name in the request, also block `admin.` hosts at
  the proxy on the public listener, not only by DNS. Blocking the name is
  enough only if the proxy also drops or overwrites `Forwarded` and
  `X-Forwarded-Host`; see the
  [headers and a check](production-install.md#proxy-in-front-of-the-web-process).
- One administrator account per person, removed when they leave
  (`/admin-list` lists them; `/close-account` closes your own).
- Set `ADMIN_URL` to the HTTPS URL with the `admin.` host name; the code
  uses it for the sign-in domain and for the links in pages.

### Audit logs

- **Admin actions.** Every `POST` to the admin site is recorded in
  `admin_account_authentication_audit_log` with the administrator, the
  request path (which names the action and object), the client address
  and the first characters of the security key's id. Parameters are
  deliberately not recorded, as they can contain secrets. Sign-ins and
  key changes are recorded the same way. See them at
  `/authentication-audit-log/admin`.
- **Customer actions.** Actions through the console or API are recorded in
  `audit_log` with the account, project, object and action. They are at
  `/audit-log` in the admin site.
- **Console sessions.** `bin/pry` in production refuses to start unless
  `PRY_AUDIT_BUCKET` or `OTEL_EXPORTER_OTLP_ENDPOINT` is set. It then logs
  every input and its **full, untruncated output**, by operator name (the
  `SUDO_USER` or `USER`), host and session id. Give every operator an own
  login so the name means something. With `PRY_AUDIT_BUCKET` set, objects
  are written with an S3 Object Lock retention of
  `PRY_AUDIT_RETENTION_YEARS` (default 6) in compliance mode; the bucket
  must have Object Lock enabled when you create it. Since the logged output
  can contain decrypted secrets, protect the bucket as you protect the
  keys.
- Keep copies of all of them outside the control plane: the first two are
  rows in its database.

The IP addresses in these logs come from the header named in
`IP_FROM_HEADER` if set, or else from `Forwarded` or `X-Forwarded-For` when
the proxy connects from a loopback or private address, or else from the
connection. Unless your proxy
[overwrites these headers](production-install.md#proxy-in-front-of-the-web-process),
they can record a value a client chose.

## Secrets and key rotation

Where each secret lives, and what rotating it costs:

| Secret | Used for | Rotation |
| --- | --- | --- |
| `CLOVER_COLUMN_ENCRYPTION_KEY` | Encrypts sensitive columns: host SSH private keys, passwords of service resources, certificate and storage keys | **No supported path.** Only one key is registered (`model.rb:19-27`), so changing it makes existing data unreadable. A rotation needs a script that decrypts every encrypted column with the old key and rewrites it with the new one, run against a stopped control plane and rehearsed on a restored copy. Not provided here |
| `KMS_DECRYPT_CLOVER_COLUMN_ENCRYPTION_KEY_WITH_ARN` or `..._WITH_GCP_KMS_KEY` | Wraps the key above in a key service, so the plain key is not in your configuration | The control plane decrypts at start with the identity it runs as. Rotate the wrapping key by the service's own means; keep the wrapped value from before until the new one works |
| `CLOVER_SESSION_SECRET` | Signs console and admin sessions; also the secret of the password-hashing function and of authentication-token HMACs (`clover.rb`, `clover_admin.rb`) | **Disruptive.** Everyone is signed out. Because the secret is part of the password hash, it is inferred that existing passwords stop verifying, so every account must reset its password, and admins need new accounts from the command line. Rotate only on suspected compromise, and rehearse first |
| `CLOVER_RUNTIME_TOKEN_SECRET` | Tokens the GitHub runner virtual machines present to `/runtime` | Used only by that feature. Changing it invalidates tokens already issued |
| Database password | `CLOVER_DATABASE_URL` | Change the role's password, update the setting, restart. The `_password` role needs the same password as the main role ([Control-plane database](control-plane-database.md#requirements)) |
| Provider, ACME, S3, SMTP, paging, Stripe and GitHub credentials | Outbound services | Create the new credential at the service, change the setting, restart, then revoke the old one. Nothing in the control plane stores them in the database |
| Per-host SSH keys | The control plane's login to each host as user `rhizome` | `Prog::RotateSshKey` generates a second key, installs it, tests a login with it and retires the old one. No code path starts it automatically; it exists with a spec. To use it, from a [console](production-install.md#ruby-console): `Strand.create_with_id(sshable, prog: "RotateSshKey", label: "start")` for each host's `Sshable`. Try one first |
| Service administrator passwords | MinIO, VictoriaMetrics and Parseable, stored encrypted in the database | No rotation procedure found |
| `HETZNER_SSH_PRIVATE_KEY` | A one-time login to `root` while a host is set up | Needed only while adding hosts. Leave it out of the environment of `respirate` the rest of the time, and give the processes it when you add hosts |

General practice, as guidance:

- Keep secrets in a secret manager and inject them at start, not in the
  image or in version control.
- Back them up separately from the database ([Backup and restore](backup-and-restore.md)).
- Do not paste secrets into a `bin/pry` session: the audit log records it.

## Database roles

The code has one real privilege separation: the role that holds password
hashes. See [Control-plane database](control-plane-database.md#requirements).
Keep the main role from owning those tables, and do not run the
processes as a superuser.

Beyond that, the code assumes a single login role does everything. You
can give each process its own role with `CLOVER_DATABASE_URL_WEB`,
`_RESPIRATE` and `_MONITOR`, but the repository ships no per-process
grants, and the password functions are granted only to the role that
ran the migrations (`migrate/ph/20230315_tables.rb`). So a runtime role
that did not run the migrations also needs `EXECUTE` on the password
functions and the other grants the migrations made. Only attempt a split
with a staging control plane and a full run of the specs against it; a
role that is too narrow fails at runtime, on a rarely used path.

## Host SSH access

- The control plane logs in to hosts as user `rhizome` with a key
  generated for that host and stored encrypted: P-384 for new hosts,
  ed25519 for hosts set up by earlier versions. Operators do not
  share it. During host setup it also installs `OPERATOR_SSH_PUBLIC_KEYS`
  for `root`, replacing root's previous authorized keys; see
  [Region bring-up](region-bring-up.md#provider-support).
- The control plane configures `sshd` on hosts at setup
  (`/etc/ssh/sshd_config.d/10-clover.conf`): public-key authentication
  only, a short list of key exchange, cipher and MAC algorithms, verbose
  logging of the key fingerprint used for each login, and a short login
  grace time (`rhizome/common/lib/sshd_config_setup.rb`). Re-apply to
  existing hosts with the SSH configuration rollout ([Upgrades](upgrades.md#host-software-rhizome)).
- On the first connection, the control plane accepts and records the host's
  keys; after that it requires them to match, and pages with
  `SshableHostKeyUpdate` when a host presents keys it does not know. The
  first connection is therefore trust on first use. Set hosts up from a
  network you trust, and check the host keys by another route for the
  first hosts.
- Hosts download software from public sites when they are set up and
  updated. See
  [Region bring-up](region-bring-up.md#host-requirements). Binaries from
  GitHub releases are fetched over HTTPS and, where the code records one,
  checked against a hash; boot images are checked against a SHA-256 in
  production. If your policy requires reviewing what runs on hosts, mirror
  and pin these, which needs changes to `rhizome/`.
- The control plane sets up and manages the host's `nftables` rules (the
  `SetupNftables` step of host setup). Change firewalling through the
  control plane, not by hand on the host, or the next reconfiguration may
  overwrite your change (inferred).

## Kernel TLS guard on hosts

CVE-2026-145930 lets a local process become root through kernel TLS. Linux
kernels from 4.20 on are affected. Until a host runs a kernel with the fix,
[ktls-guard](https://github.com/ubicloud/ktls-guard) refuses kernel TLS to
every process on it. It protects the host itself, not the kernels inside
virtual machines.

New hosts get the guard when they are set up. **Hosts you already have don't
get it from an upgrade alone:**

1. Upgrade the control plane, then [roll out rhizome](upgrades.md#host-software-rhizome)
   to every host. The guard's installer is part of rhizome.
2. Check that the hosts can reach `github.com`. They download one file,
   version 0.1.0 of the guard, and check its SHA-256 checksum:

   | Hosts | File in `https://github.com/ubicloud/ktls-guard/releases/download/v0.1.0/` | SHA-256 |
   | --- | --- | --- |
   | x64 | `ktls-guard_Linux_x86_64.tar.gz` | `4127e2de5666521a982739e9e97ac11e5623c5e7bfd8a4be0b0579e8e917f58d` |
   | arm64 | `ktls-guard_Linux_arm64.tar.gz` | `8770c8727e833b191dde62cbd24a85b39f441e5fcb3881736198988573727b20` |

3. Install it on one host first, in
   [`bin/pry`](production-install.md#ruby-console):

   ```ruby
   VmHost["<host ubid>"].incr_enable_ktls_guard
   ```

4. Then install it on the others, one after another. This is also the
   "semaphores" rollout on the admin site's "Manage Rollouts" page, with the
   class `VmHost` and the semaphore `enable_ktls_guard`:

   ```ruby
   Prog::RolloutSemaphore.assemble(
     semaphore: "enable_ktls_guard",
     ids: VmHost.where(ktls_guard: 0).select_map(:id),
     wait: "wait",
   )
   ```

5. Check the result. No host should be left with 0:

   ```ruby
   VmHost.select_order_map([:ktls_guard, :id])
   ```

**No restart is needed**, of the host or its virtual machines. The guard works
as soon as it is installed, tests itself, and is applied again at every boot
by `ktls-guard.service`. Programs on the host can't use kernel TLS while it is
on. Sockets that already use it keep it.

| `vm_host.ktls_guard` | Meaning |
| --- | --- |
| 0 | Not protected |
| 1 | The guard is installed |
| 2 | The kernel has the fix, so the guard isn't needed |
| 3 | The kernel has the fix, and the guard is still installed |

If the installation fails, there is a `KtlsGuardFailed` page with the error,
the host keeps its previous value, and nothing tries again: fix the cause and
raise `enable_ktls_guard` again. The code knows a fixed kernel for Debian 13
(6.12.122) and none for Ubuntu yet, so Ubuntu hosts get the guard whichever
kernel they run. `incr_disable_ktls_guard` removes it.

## Customer-facing settings

- `CLOVER_ALLOW_ACCOUNT_CREATION=false` closes registration, if you invite
  customers some other way (invitations to projects still work).
- `SANCTIONED_COUNTRIES` (default `CU,IR,KP,SY`) is a list of country
  codes the code keeps out of billing country choices; it is not a
  general block.
- `CLOUDFLARE_TURNSTILE_SITE_KEY` and `..._SECRET_KEY` add a challenge
  to the sign-up form if you have a Cloudflare account.
- Console accounts have password rules (8 or more characters, with
  lower case, upper case and a digit), reject common passwords and require
  email verification outside development. The console's authentication
  includes the lockout feature of Rodauth; the admin site does not.

## Keeping current with security fixes

The upstream project fixes security problems on `main` only and does not
backport (`SECURITY.md`). It publishes no releases. A control plane that
does not merge upstream `main` does not get security fixes, and a
control plane that does merge it gets every change, including
unreviewed ones, so keep your own tests in the path.

- Merge on a fixed cadence, weekly by default in
  [upstream-sync.md](upstream-sync.md), and sooner when upstream publishes
  an advisory. Watch the upstream repository's security advisories.
- Deploy merges through the process in [Upgrades](upgrades.md). A
  security fix that changes `rhizome/` reaches hosts only after a rhizome
  rollout, and a fix to a boot image only after a boot image rollout.
- Report problems you find in the upstream code to the address in
  `SECURITY.md`, not on a public issue.
- Your own dependencies matter as much: rebuild the image regularly so that
  the base image and gems stay patched, and apply operating system updates
  to hosts with the patch rollout.

## Source

- `clover.rb:170-215` (host routing, content security policy), `clover.rb:395-470,825-835`
  (console authentication), `clover_admin.rb:60-130,341-440,508-515,1760-1780,1914-1960`
  (admin site)
- `model.rb:19-27`, `config.rb`, `helpers/runtime.rb`, `model/vm.rb`
- `prog/vnet/subnet_nexus.rb:30-65`, `prog/minio/minio_cluster_nexus.rb`,
  `prog/dns_zone/setup_dns_server_vm.rb`,
  `model/victoria_metrics_resource.rb`
- `model/sshable.rb:240-330`, `prog/rotate_ssh_key.rb`,
  `prog/bootstrap_rhizome.rb`, `prog/setup_sshd_config.rb`,
  `rhizome/common/lib/sshd_config_setup.rb`, `prog/vm/host_nexus.rb`
- `prog/setup_ktls_guard.rb`, `rhizome/host/lib/ktls_guard_setup.rb`,
  `prog/rollout_semaphore.rb`
- `bin/pry`, `bin/rake-task-runner`, `migrate/ph/20230315_tables.rb`
- `Dockerfile` (runs as an unprivileged user), `SECURITY.md`
