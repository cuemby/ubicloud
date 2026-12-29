# Keeping a fork in sync with upstream

Ubicloud publishes no releases or tags. Every change, including security
fixes, lands on the `main` branch of
[ubicloud/ubicloud](https://github.com/ubicloud/ubicloud). A fork that runs
its own control plane therefore has to merge upstream `main` regularly, and
needs CI that runs the upstream test suite on each merge before it lands.

This page describes the workflows that do that on GitHub:

- `.github/workflows/hosted-ci.yml` runs the upstream checks and specs on
  GitHub-hosted runners.
- `.github/workflows/hosted-javascript-ci.yml`,
  `.github/workflows/hosted-cli-ci.yml`,
  `.github/workflows/hosted-respirate-ci.yml`,
  `.github/workflows/hosted-monitor-ci.yml`,
  `.github/workflows/hosted-rhizome.yml` and
  `.github/workflows/hosted-kubernetes-csi-ci.yml` run the JavaScript,
  `cli/ubi`, respirate, monitor, host software (`rhizome`) and Kubernetes
  storage driver checks on GitHub-hosted runners.
- `.github/workflows/upstream-sync.yml` merges upstream `main` into a branch
  every week and opens a pull request for it.

All of them skip themselves in `ubicloud/ubicloud`, so they are inert upstream.

## Branch model

- The fork's `main` is the branch you deploy from. It is never force-pushed.
- Upstream changes arrive through a pull request from a
  `sync/upstream-<sha>` branch, where `<sha>` is the abbreviated upstream
  commit being merged.
- Merge sync pull requests with a merge commit, not a squash or a rebase.
  A merge commit keeps upstream's commits in the fork's history, so the next
  sync only brings in what is new and conflicts stay small.
- Changes meant for upstream belong on branches cut from upstream `main`,
  not from the fork's `main`, so that they carry no fork-only changes.

## CI on GitHub-hosted runners

The upstream workflows in `.github/workflows/` run on runner labels such as
`ubicloud-standard-8-ubuntu-2604`, which a fork cannot use. Jobs for those
labels wait in the queue until GitHub cancels them. `hosted-ci.yml` runs the
same steps as the `ruby-checks` and `ruby-specs` jobs of `ci.yml` on
`ubuntu-24.04`:

- linters (rubocop, erb-formatter, OpenAPI, XSS and command-execution
  checks), model annotations and the Sequel schema caches, with a check that
  none of them change any file;
- migrating the test database down and back up;
- loading the production Puma configuration;
- the data plane (`rhizome`) specs;
- the control plane specs, with coverage (`rake default`) and with frozen
  core classes (`rake frozen_spec`);
- the specs under `overrides/spec`, with `OVERRIDE_DIR=overrides`.

It does not run the end-to-end tests in `e2e.yml`, which need real hosts and
cloud accounts.

To use another runner, set the `CI_RUNNER` repository variable to its label.
GitHub-hosted runners for public repositories have 4 CPUs, half of what
`ci.yml` uses, so the spec jobs take longer than upstream's.

The other hosted workflows mirror upstream workflows one to one, with the
same triggers and path filters (plus their own file):

| Hosted workflow | Mirrors | Runners |
| --- | --- | --- |
| `hosted-javascript-ci.yml` | `javascript-ci.yml` | `ubuntu-24.04` (`CI_RUNNER`) |
| `hosted-cli-ci.yml` | `cli-ci.yml` | `ubuntu-24.04` and `ubuntu-24.04-arm` |
| `hosted-respirate-ci.yml` | `respirate-ci.yml` | `ubuntu-24.04` and `ubuntu-24.04-arm` |
| `hosted-monitor-ci.yml` | `monitor-ci.yml` | `ubuntu-24.04` and `ubuntu-24.04-arm` |
| `hosted-rhizome.yml` | `rhizome.yml` | `ubuntu-24.04` and `ubuntu-24.04-arm` |
| `hosted-kubernetes-csi-ci.yml` | `kubernetes-csi-ci.yml` | `ubuntu-24.04` and `ubuntu-24.04-arm` |

Upstream runs its control plane checks, including the monitor and respirate
ones, on Ubuntu 26.04, because its production control plane runs on that
release with OpenSSL 3.5. The hosted workflows run them on Ubuntu 24.04, which
has OpenSSL 3.0. The `rhizome` and storage driver checks run on Ubuntu 24.04
upstream too.

`csi-build.yml` has no hosted version: it pushes an image and needs registry
secrets.

`hosted-postgres-ingress-ci.yml` tests the Go program in `postgres-ingress/`
on `ubuntu-24.04` (`CI_RUNNER`). It has no upstream counterpart.

The `ubuntu-24.04-arm` runners are free only for public repositories; if the
fork is private, remove that matrix entry. The upstream workflows stay
disabled, as described below.

The hosted workflows copy steps from their upstream counterparts and use the
shared `.github/actions/setup-clover` action. When a sync changes either of
those, bring the hosted workflow up to date in the same pull request, as
described under [Reviewing a sync pull request](#reviewing-a-sync-pull-request).

### Turning off the upstream workflows

GitHub does not run workflows in a fork until someone enables them on the
fork's Actions tab. Once enabled, disable the upstream workflows that use
runners or secrets the fork does not have, so that they do not leave queued
jobs on every pull request:

```sh
for workflow in build.yml ci.yml cla.yml cli-ci.yml csi-build.yml \
    daily-ci.yml e2e.yml javascript-ci.yml kubernetes-csi-ci.yml \
    monitor-ci.yml require_e2e.yml respirate-ci.yml rhizome.yml \
    trigger-e2e.yml; do
  gh workflow disable "$workflow" --repo OWNER/REPO
done
```

GitHub only lists a workflow after an event has created a run for it, so
`gh workflow disable` reports `not found` for a workflow that has never run,
and `gh workflow run` fails the same way. Check what the fork knows about:

```sh
gh workflow list --all --repo OWNER/REPO
```

To register a workflow without editing its file, trigger it once from a
throwaway pull request, then disable it and cancel the run it started:

1. Push a branch that adds a new file under each path the workflow filters
   on (for example `rhizome/` or `kubernetes/csi/`), and open a pull request
   from it. Do not edit the upstream workflow files themselves.
2. Comment on that pull request to register `trigger-e2e.yml`, which runs on
   comments and skips itself unless the comment starts with `/run-e2e`.
3. List the new workflows with `gh workflow list --all`, disable each one by
   its ID, and cancel its queued runs with `gh run cancel`.
4. Close the pull request and delete the branch.

Two workflows need special handling. `daily-ci.yml` runs on a schedule, by
hand, or on a pull request that changes its own file, so the throwaway
branch must also make a trivial change to that file; the branch is never
merged, so the upstream file on the fork's `main` stays unchanged.
`e2e.yml` runs only on a schedule or by hand, and every job in it waits on a
setup job that is skipped unless the repository variable `RUN_E2E` is
`true`. Leave that variable unset and `e2e.yml` cannot queue jobs on
Ubicloud runners, even if it is never disabled.

Disabling is a repository setting, so it survives syncs. A workflow file that
upstream adds later starts enabled: run the check below after each sync.

### Checking for new workflows after a sync

Upstream adds workflow files from time to time. After each sync, list every
workflow that names a runner label the fork does not have:

```sh
grep -nE 'runs-on:.*ubicloud|ubicloud-(standard|premium|arm)' \
  .github/workflows/*.yml | grep -v 'hosted-'
```

Compare the files this prints with the output of
`gh workflow list --all --repo OWNER/REPO`. Any file that is not listed as
`disabled_manually` needs the steps above: register it, disable it and
cancel any queued run. Then check for queued runs:

```sh
gh run list --repo OWNER/REPO --status queued
```

## The sync workflow

`upstream-sync.yml` runs every Monday at 05:23 UTC and can be started by
hand:

```sh
gh workflow run upstream-sync.yml --repo OWNER/REPO
```

It runs `.github/scripts/upstream-sync`, which:

1. fetches the fork's `main` and upstream `main`;
2. stops if the fork's `main` already contains upstream `main`, or if the
   branch `sync/upstream-<sha>` already exists (delete the branch to sync
   that commit again);
3. creates `sync/upstream-<sha>` from the fork's `main` and merges upstream
   `main` into it;
4. pushes the branch and opens a pull request to `main` whose description
   gives the number of upstream commits and any CI files upstream changed;
5. starts `hosted-ci.yml` on the branch, for the reason given under
   [Tokens](#tokens).

If the merge conflicts, the script pushes upstream's commit itself as
`sync/upstream-<sha>` and still opens the pull request. GitHub then shows the
pull request as conflicting, and its description lists the conflicting files
and the commands to resolve them on the branch. CI runs when you push the
resolution.

To try the script without pushing or opening a pull request, run it from a
clean checkout of the fork:

```sh
DRY_RUN=1 .github/scripts/upstream-sync
```

The script reads `UPSTREAM_URL`, `UPSTREAM_BRANCH` and `BASE_BRANCH` to sync
from another repository or into another branch.

### Tokens

The workflow works with the default `GITHUB_TOKEN`, with two limits that
GitHub places on that token:

- Pull requests opened with `GITHUB_TOKEN` do not start `pull_request`
  workflows. The workflow therefore starts `hosted-ci.yml` on the sync branch
  with `workflow_dispatch`, which `GITHUB_TOKEN` is allowed to do. Its checks
  appear on the pull request's head commit, but GitHub does not run CI again
  on its own when the branch changes; push to the branch as a person, or run
  `gh workflow run hosted-ci.yml --ref sync/upstream-<sha>`.
- `GITHUB_TOKEN` cannot push commits that add or change files under
  `.github/workflows/`. A sync that brings such commits from upstream fails
  at the push, with an error that says so.

Both limits go away if you add a repository secret named
`UPSTREAM_SYNC_TOKEN` holding a fine-grained personal access token or a
GitHub App installation token with read and write access to contents, pull
requests and workflows on the fork. The workflow then pushes and opens the
pull request with that token, and the pull request starts CI the normal
way.

### Scheduled runs

GitHub disables scheduled workflows in a public repository after 60 days
without activity in it. If the weekly sync stops, re-enable
`upstream-sync.yml` on the Actions tab or with `gh workflow enable`.

## Reviewing a sync pull request

1. Check that `hosted-ci.yml` and any other hosted workflow that ran passed
   on the pull request's head commit.
2. If the sync changes `ci.yml`, `javascript-ci.yml`, `cli-ci.yml`,
   `respirate-ci.yml`, `monitor-ci.yml`, `rhizome.yml`,
   `kubernetes-csi-ci.yml` or `setup-clover`, compare the change with the
   matching hosted workflow and update it on the sync branch. The description
   lists only changes to `ci.yml` and `setup-clover`; look for the others in
   the pull request's changed files.
3. Look for new workflow files under `.github/workflows/` and run the check
   under [Checking for new workflows after a sync](#checking-for-new-workflows-after-a-sync).
4. Look for new database migrations under `migrate/`, and plan when to run
   them against your deployments.
5. Merge with a merge commit.
