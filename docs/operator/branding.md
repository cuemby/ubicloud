# Branding

A control plane names its product, links to its website and shows its
logos and colours in the console, the admin site, emails, invoices and
the CLI. Each of these is a setting read from the environment, like
`BASE_URL` and `MAIL_FROM`. The defaults are the values of the Ubicloud
managed service, so a control plane that sets none of them looks exactly
like Ubicloud.

## Settings

| Variable | Default | Used for |
| --- | --- | --- |
| `PRODUCT_NAME` | `Ubicloud` | Page titles, the admin site title, logo alternative text, email subjects, bodies, sign-off and copyright, flash and error messages, help text in the console and CLI, invoice and recovery code file names |
| `SUPPORT_EMAIL` | `support@ubicloud.com` | Every support address shown in the console, in emails and in error messages, and the footer's mail link |
| `WEBSITE_URL` | `https://www.ubicloud.com` | The base of the documentation links below. Only while it has its default value, the console also links to Ubicloud's page about PostgreSQL on AWS |
| `DOCS_URL` | `$WEBSITE_URL/docs` | The documentation link in the top bar and the dashboard, and links to specific documentation pages |
| `CHANGELOG_URL` | `$DOCS_URL/changelog?ref=console` | The changelog link in the top bar |
| `SUPPORT_URL` | `$DOCS_URL/about/support` | The support tile on the dashboard. When empty, the tile opens a mail to `SUPPORT_EMAIL` |
| `TERMS_OF_SERVICE_URL` | `$DOCS_URL/about/terms-of-service` | The terms of service notice on the sign-in pages |
| `PRIVACY_POLICY_URL` | `$DOCS_URL/about/privacy-policy` | The privacy policy notice on the sign-in pages |
| `SOURCE_CODE_URL` | `https://github.com/ubicloud/ubicloud` | The source code links of the console, the admin site and emails |
| `SHOW_SOURCE_CODE_LINK` | `false` | Whether the console links the running commit's source code |
| `LOGO_PATH` | `/logo-primary.png` | The logo on light backgrounds: sign-in pages, the mobile top bar, emails and invoice PDFs |
| `LOGO_WHITE_PATH` | `/logo-white.png` | The logo on the coloured sidebar |
| `FAVICON_PATH` | `/favicon.ico` | The favicon of the console and the admin site |
| `PRIMARY_COLOR` | not set: orange (`#ea580c`) | The brand colour of the console, the admin site and emails |

The defaults in the table that start with `$WEBSITE_URL` or `$DOCS_URL`
follow those settings: setting `WEBSITE_URL` alone moves every
documentation link below it.

The terms of service and privacy policy notice is shown only when
`MANAGED_SERVICE` is `true`.

### Pages you don't have

Set a URL to an empty value, for example `DOCS_URL=`, when there is no
such page. The console then leaves out its links and shortens the
sentences around them. Not setting the variable is different: that keeps
the default.

- `WEBSITE_URL=` also empties `DOCS_URL`, and `DOCS_URL=` also empties the
  four settings below it, unless they are set themselves.
- If only one of `TERMS_OF_SERVICE_URL` and `PRIVACY_POLICY_URL` is empty,
  the notice on the sign-in pages names the other one; if both are, there
  is no notice.

For example, a brand with a website, legal pages and a support address, but
no documentation, sets these and the [service names](#service-names):

```
WEBSITE_URL=https://www.example.com
DOCS_URL=
SUPPORT_EMAIL=support@example.com
TERMS_OF_SERVICE_URL=https://www.example.com/terms
PRIVACY_POLICY_URL=https://www.example.com/privacy
MANAGED_SERVICE=true
```

### Service names

The names of databases and of the services behind them also default to
names below Ubicloud's domains. When `PRODUCT_NAME`, `SUPPORT_EMAIL` or
`WEBSITE_URL` differs from its default, the control plane refuses to start
until all of these are set to names of your own, and the error lists those
that are missing:

`POSTGRES_SERVICE_HOSTNAME`, `POSTGRES_SERVICE_HOSTNAME_V3`,
`MINIO_HOST_NAME`, `VICTORIA_METRICS_HOST_NAME`, `PARSEABLE_HOST_NAME`,
`INFERENCE_DNS_ZONE`.

[External services](external-services.md#dns-zones) says what each one
names. They are needed even for services you don't run; a name without a DNS
zone is not published anywhere.

Set all six before you create the first resource. Changing them later
renames existing resources, whose certificates and host entries keep the
old name until they are refreshed.

### Documentation links

Links to specific documentation pages, such as the load balancer
certificate section, append the path of the page in the Ubicloud
documentation to `DOCS_URL`. Documentation served elsewhere must use the
same paths. `DOCS_URL` can also stay at its default to keep linking to the
Ubicloud documentation, or be empty to have no such links.

### Logos and favicon

The logo and favicon settings are paths of files served from `public/`.
Emails link the logo below `BASE_URL`, so `BASE_URL` must be the address
users reach the console at. Invoice PDFs read the logo file from
`public/`, so `LOGO_PATH` must be a PNG or JPEG file. The upstream logos
are 1146×144 pixels; other logos are scaled to the height of the
upstream ones. The favicon's type is taken from its extension.

To use other images without changing `public/`, mount a directory into
`public/` and point the settings at it, as the local lab does.

### Primary colour

`PRIMARY_COLOR` is a `#rrggbb` value used as shade 600 of the console's
`primary` colour, the shade of buttons and links. The other shades,
from 50 to 950, are blended from it towards white and black. The
console's stylesheet, `assets/css/app.css`, uses them through
`--primary-NNN` CSS variables, which default to its `--orange-NNN`
colours; when `PRIMARY_COLOR` is set, the console layout replaces the
variables in an inline style element, which its Content-Security-Policy
allows by hash. The admin site's
accent and link colours and the emails' button and background colours
follow the same setting.

Orange that marks a warning or a chart series is not part of the brand
colour and stays orange.

### Source code link

The signed-out pages' footer always links to `SOURCE_CODE_URL` with the
GitHub icon. When `SHOW_SOURCE_CODE_LINK` is `true`, the signed-out pages'
footer and the signed-in console's top bar also link to the source code
of the running commit, `$SOURCE_CODE_URL/tree/<commit>`,
or to `SOURCE_CODE_URL` when the commit is unknown. The admin site's
footer links the commit to `$SOURCE_CODE_URL/commit/<commit>`. The commit
comes from `GIT_COMMIT_HASH`, which `loader.rb` sets from
`HEROKU_BUILD_COMMIT`, `GIT_REV` or `git rev-parse HEAD`, and is
`unknown` when none of these is available. The URL forms are those of
GitHub.

A modified control plane that users reach over a network must offer them
its source code under the AGPL, so `SOURCE_CODE_URL` should point at the
repository the running code is built from.

## API clients

- **`ubi` CLI:** it uses `UBI_URL` when set, and otherwise its built-in
  default, `https://api.ubicloud.com/cli`. Set `UBI_DEFAULT_URL` when
  running `rake ubi` or `rake ubi-release` to build a binary with another
  default; see [cli/README.md](../../cli/README.md).
- **`bin/ubi`:** it uses `UBI_URL` when set.
- **Ruby SDK:** the `net_http` adapter takes the API URL as its
  `base_uri` argument.
- **OpenAPI:** `openapi/openapi.yml` names Ubicloud in its description,
  contact and server. `rake openapi_branded OUTPUT=<file>` writes a copy
  with these taken from `PRODUCT_NAME`, `WEBSITE_URL`, `SUPPORT_EMAIL` and
  `API_URL`, for publishing API documentation. Give it a real `WEBSITE_URL`,
  not an empty one. The control plane keeps
  validating requests against the original file.

## Not configurable

These keep the Ubicloud name whatever the settings are, because they
are identifiers rather than text for users, or because changing them
would break existing data:

- the `Ubicloud` tag on cloud provider resources, and the organisation in
  the subjects of internal certificates;
- GitHub runner labels such as `ubicloud-standard-2`;
- the name of the `ubi` CLI program;
- internal names such as Clover and class names;
- the keys of stored invoice PDFs, `Ubicloud-YYYY-MM-<number>.pdf`; the
  names of invoice attachments and downloads follow `PRODUCT_NAME`.

## Placeholder brand

[overrides/brand/](../../overrides/brand/) holds a neutral placeholder
brand: `brand.env` with a value for each setting, and the logos and
favicon it points at. The [local lab](local-lab.md) loads `brand.env`
and serves the directory at `/brand`. For a real deployment, copy the
file, set the values, and serve the images from `public/`.
