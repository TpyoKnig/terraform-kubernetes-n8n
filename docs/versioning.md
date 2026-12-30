# Version currency policy

This module pins a lot of versions: the n8n chart and application image, the
Valkey chart, the CloudNativePG Postgres image, five Terraform providers (plus
two more carried only by DNS-provider examples), the Terraform CLI floor, and
the CI toolchain that gates every PR. Each pin was deliberate at the time it
was set, and each one can go stale the moment upstream ships a new release.
This doc is the inventory of every pin, where it lives, and the bump policy
for keeping it current on a cadence instead of waiting for a user to report a
version nobody re-checked.

It is the Kubernetes sibling of
[`terraform-aws-n8n/docs/versioning.md`](https://github.com/n8n-io/terraform-aws-n8n/blob/main/docs/versioning.md)
and keeps that doc's shape and tier names on purpose. The deltas below follow
from this module having no cloud account and no cluster of its own (see
AGENTS.md): there is no EKS/GKE/AKS version list to track, no managed
database engine, and no controller chart this module installs. KEDA,
cert-manager, ingress-nginx and the CloudNativePG operator are all
caller-owned (`docs/shared-responsibility.md`), so this module pins nothing
about any of them.

## Inventory

| Pin | Lives in | Tier |
| --- | --- | --- |
| `kubernetes` provider constraint | `versions.tf` (root, every `examples/*`, and `modules/cluster-capacity`: 9 files total) | Verification-required |
| `helm` provider constraint | `versions.tf` (root and every `examples/*`: 8 files; neither submodule declares `helm`) | Verification-required |
| `random` provider constraint | `versions.tf` (root and every `examples/*`: 8 files; the two submodules do not use `random`) | Patch-safe |
| `time` provider constraint | `versions.tf` (root and every `examples/*`: 8 files; `modules/cluster-capacity` does not use `time`, `modules/tls-letsencrypt` does not either) | Patch-safe |
| `kubectl` (`gavinbunney/kubectl`) provider constraint | `versions.tf` (root, every `examples/*`, and `modules/tls-letsencrypt`: 9 files total) | Verification-required (every custom resource this module applies itself goes through it: the CNPG `Cluster`, the `Pooler`, and the `ClusterIssuer` in `modules/tls-letsencrypt`; see AGENTS.md) |
| `cloudflare` provider constraint | `examples/homelab-cloudflare/versions.tf`, `examples/homelab-cloudflare-split-ingress/versions.tf` | Verification-required |
| `godaddy-dns` (`veksh/godaddy-dns`) provider constraint | `examples/homelab-godaddy/versions.tf` | Patch-safe |
| `required_version` (Terraform CLI floor) | 10 `versions.tf` files: root, every `examples/*`, both `modules/*` | Verification-required. Must stay equal to CI's `TF_VERSION` and `TF_FLOOR_VERSION` pins' floor and match across all ten files; see AGENTS.md ("The floor is `>= 1.11`") for the load-bearing reasons it moved from `>= 1.9`, and `tests/scripts/check-terraform-floor.sh` for the check that enforces it |
| `n8n_chart_version` default | `variables.tf` | Minor-required. The variable also enforces a floor: chart major `2` or higher, and not a `2.0.0-rc.N` candidate (see "Chart 2.0 pins" below) |
| `n8n_image_tag` default | `variables.tf` | Minor-required (it is the n8n *application* version, independent of the chart; see `docs/helm-chart-coverage.md`). While the chart is `2.x` it must read as n8n 3.x or be null, enforced by a precondition on `helm_release.n8n` |
| `valkey_chart_version` default | `variables.tf` | Minor-required |
| `cnpg_postgres_image_tag` default | `variables.tf` | Not a pin to bump: `"18-minimal-trixie"` is a floating major tag by design (the variable's own description), and `ghcr.io/cloudnative-pg/postgresql` republishes it against the newest `18.x` minor on every image build. See "What this policy deliberately does not force" |
| `TF_VERSION`, `TF_FLOOR_VERSION`, `TOFU_VERSION`, `TFLINT_VERSION`, `HELM_VERSION`, `CHECKOV_VERSION`, `TERRAFORM_DOCS_VERSION`, `MARKDOWNLINT_VERSION` | `.github/workflows/terraform-tests.yml` | Verification-required (`TOFU_VERSION` and `HELM_VERSION` are checked by `tests/scripts/check-version-drift.sh`; `CHECKOV_VERSION` doubles as the pin `tests/scripts/check-checkov.sh` enforces locally; `TF_FLOOR_VERSION` doubles as the pin `tests/scripts/check-terraform-floor.sh` enforces against every `required_version` above; rerun `task chart-check` after changing `HELM_VERSION`; `MARKDOWNLINT_VERSION` is checked against npm's `markdownlint-cli` release) |
| `docs/helm-chart-coverage.md`'s declared chart version | `docs/helm-chart-coverage.md` | Must equal `n8n_chart_version`'s default; checked by `tests/scripts/check-helm-chart-coverage.sh` (`task chart-coverage`), a local script this repo's CI does not run |

## Bump tiers

**Patch-safe.** A newer patch/minor release with no known breaking change and
no plan-time diff for existing deployments. Bump in the same PR as any other
change, or standalone with a one-line CHANGELOG entry. No re-verification
beyond the normal `task ci` loop (`terraform fmt`/`validate`/`test`, tflint,
banners, naming, docs, markdown) plus `task checkov`.

**Minor-required.** Moves a default that changes what `terraform apply`
deploys. A caller that never set the corresponding variable in their own
`module` block is not shielded by that omission: Terraform resolves the
variable to the module's new default on that caller's very next apply, with
no config change of their own. For `n8n_chart_version` or `n8n_image_tag`
that means an in-place `helm upgrade` that rolls the release's pods; for
`valkey_chart_version`, the same against the Valkey release when
`redis_backend = "valkey"`. This module is still pre-1.0, and the
[stability contract](../README.md#stability-and-versioning) treats a changed
default as a minor-version-boundary change regardless. Needs: a CHANGELOG
entry under **Changed** naming the old and new value and stating plainly
that unpinned callers move too, a `docs/helm-chart-coverage.md`
re-verification when it's the n8n chart (rendered with `terraform console`
and diffed against the chart's own `values.yaml` at the candidate tag; see
that doc's own history for the method), a passing
`tests/scripts/check-n8n-chart.sh` when it's a chart this module templates
against, and, for `n8n_image_tag`, a passing
`tests/scripts/check-webhook-routes.sh` (`task webhook-routes`), run from a
checkout whose `n8n_image_tag` default is the new tag (it reads that default
from `variables.tf`, not from a root-module override): if the new n8n
registers a production webhook route that `n8n_webhook_path_prefixes` does
not cover, add the entry in the same pull request.

**Verification-required.** A provider major, the Terraform CLI floor, or a CI
toolchain pin whose major version carries real breaking-change risk. These
are release-sized work in their own right. Needs, at minimum: the upstream
release's own upgrade guide read in full, a plan-time diff against every
affected resource, and a CHANGELOG entry. A `kubernetes` provider major is
the one most likely to rename or restructure a resource type this module
manages directly (the namespace, Secrets, the CNPG-adjacent
`kubernetes_secret_v1`/`kubernetes_config_map_v1` resources, the webhook HPA);
check first whether the provider supports a `moved` block across any
affected rename before renaming the resource type in source, the same
caution `terraform-aws-n8n/AGENTS.md` documents for its own
unversioned-to-`_v1` Kubernetes resource history.

## Chart 2.0 pins

Chart `2.0.0` is the first chart this module's values target without a
compatibility path, so three coupled pins are checked rather than left to
convention:

- **`n8n_chart_version` must be chart major `2` or higher.** The module sends
  chart 2.0's `env.shared`, `env.worker` and `env.taskRunner` maps, which a
  chart `1.x` ignores (it renders its own pre-2.0 `config.extraEnv`), so n8n
  would start with no database, Redis or encryption key. The `2.0.0-rc.N`
  candidates are rejected too: both ship an n8n `2.x` appVersion whose main
  cannot start under the task runner settings the module sends.
- **`n8n_image_tag` must be an n8n `3.x` version, or null, while the chart is
  `2.x`.** Chart `2.0.0` sets `N8N_RUNNERS_MODE=external` on main, gives main
  no runner token and no longer sets `OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS`,
  which is the n8n 3.x setup. A precondition on `helm_release.n8n` fails the
  plan for a tag that reads as a version below 3.0 (or, for a custom image
  whose tag carries no version, for an `n8n_task_runner_image_tag` below 3.0).
  The rule is scoped to chart major `2`: a later major sets its own n8n floor,
  which this module cannot know.
- **The chart's `values.schema.json` rejects unknown keys.** A chart bump
  therefore needs a render of the module's own values through the candidate,
  not only a `values.yaml` diff: `task chart-check`
  (`tests/scripts/check-n8n-chart.sh`) does that. A minor chart release can
  retire a key the module sends and fail the apply, where chart `1.x` ignored
  it.

The reserved names in `local.n8n_managed_env_names` carry a `[chart]` tag when
chart `2.0.0` also fails the render on the name, and a `[module]` tag when only
the module's plan-time guard does. Re-check the tags on a chart bump: set the
name in `env.shared` on module defaults and run `helm template` against the
candidate; a failure means `[chart]`.

Upgrading an existing deployment across this boundary moves n8n from 2.x to 3.x
in one step, which is one-way. See
[Upgrading n8n](./upgrading-n8n.md#chart-1210-to-200-n8n-2496-to-341).

## What this policy deliberately does not force

- **`cnpg_postgres_image_tag` staying a floating major tag.** The default,
  `"18-minimal-trixie"`, tracks upstream automatically: `ghcr.io` serves the
  newest `18.x` minor under that exact tag on every image rebuild, without
  any input change here. `tests/scripts/check-version-drift.sh` reports this
  pin as `OK` with the minor it currently resolves to for visibility, never
  as `DRIFT`, the same way `terraform-aws-n8n`'s own un-pinned EKS add-on
  versions are "nothing to bump" rather than drift. Pinning an exact minor
  (e.g. `"18.4-minimal-trixie"`) is this module's documented upgrade path for
  moving between Postgres majors (see the variable's own description); a
  deployment that has done that is outside what the automated check covers
  and needs a manual compare against `ghcr.io/cloudnative-pg/postgresql`'s
  own tag list.

- **Redis → Valkey is not a question this module revisits here.** The module
  already defaults `redis_backend` to Valkey and documents Redis OSS as the
  non-default `redis_backend = "redis"` path (see `redis_valkey.tf`'s header
  and the matching `postgres_lan.tf`-adjacent backend variables); there is no
  separate engine-family migration pending the way the AWS sibling's
  ElastiCache note describes, because this module never ran a Bitnami/Docker
  Hub Redis image to begin with.

## What the automated drift report cannot see

`tests/scripts/check-version-drift.sh` (run weekly by
`.github/workflows/version-drift.yml`, and on demand via `task
version-drift`) checks every pin reachable from a public API with no cloud
credentials and no cluster:

- The five root Terraform providers (`registry.terraform.io`), compared
  against each constraint rather than a single pinned version, using the
  same constraint grammar `tests/scripts/lib/constraints.sh` evaluates
  (`~>`, `>=`, `>`, `<=`, `<`, `!=`, `=`, or a bare version, comma-separated).
  A constraint that already admits the latest release is `OK`, not `DRIFT`.
  Only a constraint this evaluator cannot parse, or a latest release that is
  not a plain `X.Y.Z` version, is an explicit `ERROR`.
- The two example-only providers (`cloudflare`, `godaddy-dns`), same
  evaluator, read from the one example `versions.tf` each lives in.
- The CI toolchain (`hashicorp/terraform`, `terraform-linters/tflint`,
  `opentofu/opentofu` and `terraform-docs/terraform-docs` via GitHub releases;
  `helm/helm` matched to the Helm v3 dependency in the root-locked
  `hashicorp/helm` provider's tagged `go.mod`; `checkov` via PyPI, since it is
  pinned as a pip version rather than a GitHub release tag; and `markdownlint-cli`
  via npm). `task chart-check` enforces the same Helm CLI pin as CI.
  GitHub release lookups send the workflow's per-run `GH_TOKEN` (or
  `GITHUB_TOKEN`) to `api.github.com` only, and only when set, so
  unauthenticated rate limits do not fail them. The provider's tagged `go.mod`
  is fetched from `raw.githubusercontent.com` without authentication.
- The n8n Helm chart, against its own `oci://ghcr.io/n8n-io/n8n-helm-chart`
  registry's anonymous tag list via a short-lived unauthenticated token and
  the Docker Distribution `tags/list` API. `ghcr.io` does expose a public,
  unauthenticated tag index. Only plain `X.Y.Z` tags count: the registry also
  carries prereleases (e.g. `1.17.0-preview.workerpools.1`) and non-version
  tags (`artifacthub.io`, `sha256-...` digests).
- The n8n application version (`n8n_image_tag`), against `n8n-io/n8n`'s own
  GitHub releases, filtered to the `n8n@X.Y.Z` tag family. That repository is
  a monorepo whose release tags also carry per-package prefixes
  (`@n8n/n8n-nodes-base@...`) and moving marker tags (`latest`, `beta`,
  `stable`) that jump onto whichever numbered release published most
  recently, so only the `n8n@` family is the core application's own version
  history. `n8n_image_tag = null` (delegate to the chart's own `appVersion`)
  is reported as an explanatory `OK`, since there is no pin to be behind.
- The Valkey chart, against `valkey-io/valkey-helm`'s own repository
  `index.yaml` (the Helm repository protocol, not OCI). That repository also
  serves `valkey-operator` and `valkey-resources` from the same index, so the
  check scopes its version scan to entries named `valkey` specifically.
- `cnpg_postgres_image_tag`, reported as `OK` with the minor it currently
  resolves to on `ghcr.io/cloudnative-pg/postgresql`, not compared against a
  single "latest" value (see "What this policy deliberately does not force").

Each pin is classified `DRIFT` (behind upstream, or a provider constraint
that no longer admits the latest release), `OK` (current, admits the latest
release, or a deliberately floating tag tracking upstream on its own), or
`ERROR` (the upstream lookup failed, or the script cannot evaluate the pin's
form), closing with a one-line summary count of pins behind upstream and
errors. The script exits 0 even when a lookup fails (it still exits 1 if
`curl`, `jq` or `python3` is missing, which is the only failure
`.github/workflows/version-drift.yml`'s sync step treats as fatal: it has no
`if: always()`, so the step is skipped and the tracking issue is left
unchanged). It syncs the report to one tracking issue identified
by its exact title, "Version drift report (automated)"; a `version-drift`
label is added to it when missing, so another issue is never mistaken for
the tracker (the most recently closed matching issue, by `closedAt`, is
picked when none is open). A complete report replaces the body, except a
clean report that finds no tracking issue at all, which creates nothing. A
comment listing new and resolved findings is posted whenever the
`DRIFT:`/`ERROR:` lines change and some remain, whether the issue stays
open or reopens, since an issue body edit notifies nobody; closing the
issue posts its own notice instead, not a findings list. The issue closes
when a report has neither, and reopens when the findings change to a
different, non-empty set while it is closed (a change that resolves to
none while closed does not reopen it: the body is still refreshed, but it
stays closed). Closing it by hand with unchanged findings is respected, so
later reports only refresh the body until the findings change. An
incomplete report (a crash, or exit 1 for a missing
tool) writes nothing to the issue, not even the label, and fails the run
instead. A report with `ERROR:` lines is still synced, but those lines do
not fail the run on their own: there is no step after the sync that
inspects them, so a failed lookup is visible in the issue and the job
summary, not as a red run. The decision (what to create, update, comment,
close, or reopen) lives in `tests/scripts/drift-issue-sync.sh`, whose
offline self-test runs via `task version-drift`; the workflow step itself
only performs the GitHub writes, through `gh`.

It cannot see, and does not attempt to check, the one thing with no public
API at the granularity that matters here:

- **Whether a specific `cnpg_postgres_image_tag` minor, or a specific
  `n8n_image_tag`, is what you actually want running.** The report proves a
  version exists upstream, not that it is the right one to move to for a
  live deployment; read `docs/upgrading-n8n.md` and the chart's own release
  notes before pinning a newer value.

## Cadence

Review the weekly drift report every time it lands. A patch-safe pin behind
latest: bump it in the next PR that touches that file anyway, no separate
issue needed. A minor- or verification-required pin behind latest: open an
issue using this doc's tiers to scope the work.
