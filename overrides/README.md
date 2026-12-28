# Overrides

Files in this directory change the behaviour of the control plane without
editing upstream files. They are loaded only when the `OVERRIDE_DIR`
environment variable points at this directory.

`lib/overrider.rb` maps the source file of each Sequel model and each prog to
the same relative path under `OVERRIDE_DIR`. When `model/project.rb` defines
`Project`, Overrider loads `overrides/model/project.rb` if it exists, then
prepends `Project::PrependMethods` onto `Project` and
`Project::PrependClassMethods` onto its singleton class. Methods defined in
those modules run before the class's own methods and can call `super`.

Only classes that inherit from `Sequel::Model` or `Prog::Base` are
overridable this way.

`model/project.rb` here is a minimal example that adds
`Project.overrides_loaded?`. Its spec runs with:

```
OVERRIDE_DIR=overrides bundle exec rspec overrides/spec
```

`brand/` holds a neutral placeholder brand: `brand.env` sets the
branding settings and the service names, and the images it points at are
served at `/brand` by the local lab. See `docs/operator/branding.md`.

`billing/` holds a placeholder invoice issuer, `invoice_issuers.yml`, and
placeholder billing rates for a placeholder location, `billing_rates/`.
`billing.env` points the billing settings at them for the local lab. None
of them is real. See `docs/operator/billing.md`.

See `docs/operator/local-lab.md` for running a local control plane with these
overrides loaded.
