# Local lab

A local lab is a control plane running on one machine with Docker Compose.
It is for trying the console, testing overrides and configuration, and
reproducing problems. It does not manage any hosts: to create virtual
machines, a control plane needs bare metal or cloud hosts, which this page
does not cover.

The lab uses `demo/docker-compose.yml`, the setup described in the README,
together with the overlay `demo/docker-compose.lab.yml`. The overlay:

- builds the image from your checkout instead of pulling
  `ubicloud/ubicloud:latest`, so the lab runs your code;
- sets `OVERRIDE_DIR=/app/overrides`, so the overrides in `overrides/` are
  loaded (see [overrides/README.md](../../overrides/README.md));
- runs as the Compose project `ubicloud-lab`, with no fixed container
  names, so it does not collide with a plain demo setup;
- does not publish PostgreSQL on the host, and publishes the console on
  `127.0.0.1` only;
- sets `SYNC=1`, so the app's log output is not buffered;
- applies the placeholder brand in `overrides/brand/`: it loads
  `brand.env` and serves the directory at `/brand` (see
  [Branding](branding.md));
- applies the placeholder invoice issuer and billing rates in
  `overrides/billing/`: it loads `billing.env`, which points
  `INVOICE_ISSUERS_FILE` and `BILLING_RATES_EXTRA_DIR` at them (see
  [Billing](billing.md));
- sets `BASE_URL` to the lab console, so links in emails work, and
  `GIT_COMMIT_HASH` from `LAB_GIT_COMMIT_HASH`, for the source code link.

Billing is off: the control plane enables Stripe billing only when
`STRIPE_SECRET_KEY` is set, and `demo/generate_env` does not set it. So
the monthly invoicing job does not run, and nothing is ever charged.

## Requirements

- Docker Engine with Compose v2.24.4 or newer (the overlay uses the
  `!reset` and `!override` tags).
- Enough memory and time for the image build, which installs Node.js
  packages and compiles native Ruby gems.
- Port 3000 free on `127.0.0.1`, or another port set in `LAB_CONSOLE_PORT`.

## Start the lab

Run these from the root of the checkout.

```sh
# Generate demo/.env with random secrets. It refuses to overwrite an
# existing file.
./demo/generate_env

LAB_GIT_COMMIT_HASH=$(git rev-parse --short=8 HEAD) \
  docker compose -f demo/docker-compose.yml -f demo/docker-compose.lab.yml up -d --build
```

Without `LAB_GIT_COMMIT_HASH`, the source code link points at the
repository instead of the running commit.

The first build takes several minutes. Compose then starts PostgreSQL, runs
the migrations in the `db-migrator` container, and starts the `app`
container, which runs the web server, `respirate` and `monitor` from the
`Procfile`.

To save typing, set the files once per shell:

```sh
export COMPOSE_FILE=demo/docker-compose.yml:demo/docker-compose.lab.yml
docker compose ps
```

The rest of this page assumes `COMPOSE_FILE` is set this way.

## Check that it works

The migrations container should have exited with status 0, and `app`
should be running:

```sh
docker compose ps -a
docker compose logs db-migrator | tail
docker compose logs app | tail
```

Open <http://localhost:3000>. The console redirects to its login page.
Create an account at <http://localhost:3000/create-account>. `demo/.env`
sets `RACK_ENV=development`, in which account verification is off, so you
can log in with the new account at once. The console then opens the
dashboard of the account's default project.

Outside production, the control plane writes email to the log instead of
sending it. The overlay sets `SYNC=1` so that log output, including email,
appears without delay:

```sh
docker compose logs -f app
```

The console shows the placeholder brand: the title starts with "Example
Cloud", the sidebar is teal and shows the placeholder logo, and the top
bar links to the source code.

The project's Billing page says "Billing is not enabled. Set
STRIPE_SECRET_KEY to enable billing."

Check that the placeholder invoice issuer is loaded:

```sh
docker compose exec app ruby -e 'require "./loader"; puts InvoiceRules.issuer_info(InvoiceRules.issuers["default_issuer"])[:name]'
```

This prints `Example Cloud Ltd`.

Check that the example override is loaded:

```sh
docker compose exec app ruby -e 'require "./loader"; p Project.overrides_loaded?'
```

This prints `true`. With `OVERRIDE_DIR` unset it fails with `NoMethodError`.

## Change the code or the overrides

The image contains a copy of the checkout. After changing code or
overrides, rebuild and restart:

```sh
docker compose up -d --build
```

## Stop and remove the lab

```sh
# Stop the containers, keeping the database
docker compose stop

# Remove the containers, the network and the database volume
docker compose down --volumes

# Optionally remove the image and demo/.env as well
docker image rm ubicloud-lab:local
rm demo/.env
```

`docker compose down --volumes` deletes the lab database. Keep `demo/.env`
as long as the database volume exists: the database roles are created with
the passwords in the `.env` file present when the volume was first
initialised, so a new `.env` only works with a new, empty volume.
