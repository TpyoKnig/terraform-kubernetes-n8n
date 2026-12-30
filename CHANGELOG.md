# Changelog

All notable changes to this module are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this module adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.6.0], The chart 2.0 and n8n 3 round

This release syncs the module with `n8n-io/terraform-aws-n8n` `main`
(upstream `7e91a42..7d80f77`, 70 commits, each triaged). Its headline is the
n8n Helm chart 2.0 upgrade (n8n-io/terraform-aws-n8n#206), now paired with this
module's 3.7.6 default image (chart appVersion 3.4.1), and the opt-in atomic
release and n8n-owned task timeout that came with it (#224): a one-way upgrade,
so read **Breaking** first. Alongside it come worker scale-to-zero and KEDA
pause (#145, #149, #185, #188), a configurable task-runner image repository
(#168), plan-time guards for deprecated and
chart-owned environment names (#148, #160), 63-character DNS label bounds
(#127), and the CI and test tooling upstream added (a markdownlint gate #128,
a second checkov pass #130 and #199, a Helm values render job #222, drift
check hardening #191, #196 and #232, and smoke test hardening #152 and #155).
The AWS, EKS, RDS and licence-only upstream changes have no counterpart in a
Community-edition, workload-only module and are not ported.

### Breaking

This release moves the n8n Helm chart `1.21.0` -> `2.0.0` and, with the
default `n8n_image_tag`, n8n `2.49.6` -> `3.7.6`. Read
[docs/upgrading-n8n.md](./docs/upgrading-n8n.md#chart-1210-to-200-n8n-2496-to-341)
before you apply. The changes that need a decision or an action:

- **BREAKING: Terraform 1.13 or newer is required**
  (n8n-io/terraform-aws-n8n#183, n8n-io/terraform-aws-n8n#189). Every `required_version` (root,
  both submodules and all examples) moves from `>= 1.11` to `>= 1.13`, so
  `terraform init` on 1.11 or 1.12 fails with an unsupported Terraform Core
  version error. Upgrade the CLI locally and in automation; adjust any caller
  `required_version` with no overlap with `>= 1.13` before using this release.
  Preserve deliberate higher minimums. `terraform test` on 1.12.x and earlier
  leaks about one provider process per run block, which
  is why the floor is 1.13 and not 1.12. CI's `TF_FLOOR_VERSION` is now
  `1.13.5`. No inputs, outputs, resources or state change. Stay on the
  previous module release to keep Terraform 1.11 or 1.12.
- **BREAKING: n8n 3.0's database migration is one-way.** n8n 3.0 changes the
  database on its first start, and n8n 2.x cannot run against it
  afterwards. In n8n 2.x, open **Settings > Migration Report** and fix what it
  marks "Upgrade blocked" and "Executions will fail", then back up the
  database and keep the `N8N_ENCRYPTION_KEY` with the backup, before you
  apply. Going back to n8n 2.x means restoring that backup, then rolling the
  release back (see the rollback procedure in the upgrade guide).
- **BREAKING: chart `1.x` and `2.0.0-rc.N` are rejected at plan.** With chart
  major 2, readable n8n image versions below 3.0 are also rejected; this guard
  does not enforce a floor for later chart majors or unreadable/null tags. The
  module sends the chart 2.0 values schema, which chart `1.x` ignores (n8n
  would start with no configuration at all), and chart 2.0's task-runner
  settings prevent n8n 2.x from starting.
- **A failed n8n upgrade no longer rolls itself back**
  (n8n-io/terraform-aws-n8n#224). `n8n_helm_atomic` defaults to `false`;
  earlier versions always ran the n8n release with `atomic` and
  `cleanup_on_fail` on. A failed apply can leave partially updated Kubernetes
  objects, for you to inspect and reconcile before fixing forward or rolling
  back by hand. Keep it `false` for this upgrade:
  an automatic rollback would start n8n 2.x on a database n8n 3.x has already
  migrated. On a first install a failed apply is not saved to state on
  `hashicorp/helm` 3.3.0 and the next apply fails with `cannot re-use a
  name`; see `docs/troubleshooting.md`. The Valkey release stays atomic.
- **JavaScript Code node tasks stop after 60 seconds**
  (n8n-io/terraform-aws-n8n#224). `n8n_task_runner_timeout` now defaults to
  `null`, so n8n 3.0's own default applies, instead of the `300` the module
  pinned. Python tasks already stopped at 60 on n8n 2.x. Set
  `n8n_task_runner_timeout = 300` to keep the old limit.
- **The task runner token moves to its own Secret, `n8n-task-runner-token`,
  and it is a new token.** Chart `1.x` generated the token into a Secret named
  `n8n-task-runners`, which chart 2.0 never renders, so the upgrade deletes
  it (the ConfigMap of the same name that holds the launcher config is a
  different object and stays). The module now generates the token with
  `random_password.task_runner_token` and writes it to
  `kubernetes_secret_v1.n8n_task_runner_token`. The runner and its broker are
  in the same pod and every pod restarts on this upgrade, so nothing needs
  the old value. Repoint anything outside the module that read the old
  Secret.
- **The core Secret `n8n-secrets` is read for `N8N_ENCRYPTION_KEY` only.**
  The module keeps writing `N8N_HOST`, `N8N_PORT` and `N8N_PROTOCOL` into it
  for a rollback to chart `1.x`; chart 2.0 never reads them.
  `n8n_encryption_key_secret_ref` needs only the one key now.
- **n8n 3.0 changes defaults the module leaves to n8n:** unverified community
  packages are no longer installed or loaded
  (`n8n_unverified_packages_enabled`), the Compression node drops to 256 MiB
  decompressed and 1,000 archive entries
  (`n8n_compression_max_decompressed_size_bytes`,
  `n8n_compression_max_zip_entries`), the Content-Security-Policy is enforced,
  and Chat Hub is off. The CSP and Chat Hub have no typed input; use
  `n8n_extra_env` (the upgrade guide lists the variables).
- **Chart 2.0 pod defaults:** pods no longer mount a Kubernetes API token
  (`serviceAccount.automountServiceAccountToken` is `false`), the chart no
  longer creates its Role and RoleBinding (`rbac.create` is `false`) and sets
  `enableServiceLinks: false`. n8n reads none of these. The
  `n8n_network_policy_enabled` allowlist is unchanged: the module sends the
  same four egress rules explicitly, because chart 2.0 would otherwise allow
  all egress.
- **`n8n_extra_env` and `n8n_extra_env_from_secret` reject more names** and no
  longer expand `$(VAR)` references. Literal values supplied through
  `n8n_extra_env` become readable from the ConfigMaps in the n8n namespace.
  `N8N_HOST` and `N8N_PROTOCOL` are no longer reserved.
- **`n8n_worker_concurrency` now defaults to `null`.** The effective default
  does not change: `n8n_execution_concurrency_limit` was already `-1`, so
  workers already ran at n8n's own `10`. Setting `n8n_worker_concurrency`
  together with a non-`-1` `n8n_execution_concurrency_limit` now fails
  `terraform plan`, because chart 2.0 fails the render when both reach a
  worker.
- **Filesystem binary data mode** (`n8n_binary_data_mode = "filesystem"`) now
  delivers the mode through a new ConfigMap, `n8n-binary-data`, referenced
  from `env.shared`. No action: the mounts and the effective setting are
  unchanged.
- **Webhook processors keep their CPU `HPA`.** On the KEDA path the module
  still creates `n8n-webhook-processor-supplementary` and now sends
  `hpa.webhookProcessor.enabled = false`, because chart 2.0 would otherwise
  render a second HPA beside it.
- **`n8n_extra_helm_values` rejects overlays that shadow values the module
  manages**, at plan time and whether or not `create_n8n_workload` is set,
  so the infrastructure-only outputs always match what the chart renders.
  Rejected: `serviceAccount.name` or
  `serviceAccount.create` while `n8n_image_pull_secrets` is non-empty;
  `taskRunners.customConfig` while `n8n_task_runners_enabled = true`;
  `N8N_DEFAULT_BINARY_DATA_MODE` or `N8N_STORAGE_PATH` under `env.shared` or
  `env.worker` while `n8n_binary_data_mode = "filesystem"`; and, under the
  same conditions, an overlay that nulls `serviceAccount`, `taskRunners`,
  `env`, `env.shared` or `env.worker` or replaces it with a non-map. `image`
  must stay a map in every case. `image.tag`, `taskRunners.enabled` and
  `queueMode.enabled` are rejected in every case too: use `n8n_image_tag` and
  `n8n_task_runners_enabled` (queue mode is always on). Move the setting to
  the typed input, or drop it from the overlay.
- **Other values that used to pass and now fail `terraform plan`:**
  - `N8N_AVAILABLE_BINARY_DATA_MODES` and `WEBHOOK_URL` in `n8n_extra_env` or
    `n8n_extra_env_from_secret`. n8n ignores both; remove the entry, and set
    `n8n_webhook_url` in place of `WEBHOOK_URL`.
  - A dot-separated label longer than 63 characters in an
    `n8n_dns_config.searches` entry, or in the Secret names of
    `n8n_image_pull_secrets`, `n8n_credentials_overwrite_secret_ref` and
    `n8n_extra_env_from_secret`.
  - A bare `n8n_image_repository` name of 248 to 255 characters, which Docker
    could never pull.

Verified live on Talos: an apply from 0.5.1 (chart `1.21.0`, n8n `2.49.6`) with
a workflow and a credential in place planned `2 to add, 2 to change, 0 to
destroy`, migrated the database to n8n `3.4.1`, left the workflow and the
credential working, and left the next plan empty. The editor was unavailable
for about 50 seconds while main restarted; webhooks kept answering. The same
upgrade was repeated with this release's `3.7.6` default: same plan, database
migrated to n8n `3.7.6`, workflow and credential still working, empty next
plan, editor unavailable for about 30 seconds. See "Live verification" in the
upgrade guide.

### Added

- Infrastructure-only mode, ported from n8n-io/terraform-aws-n8n#217 and #233.
  `create_n8n_workload = false` (default `true`, so the plan is unchanged and
  no resource address moves except `helm_release.n8n` -> `helm_release.n8n[0]`,
  carried by a `moved` block) provisions the namespace when
  `create_namespace = true`, CloudNativePG and its readiness Job when
  `postgres_backend = "cnpg"`, the optional Pooler and CNPG LAN Service when
  their inputs enable them, and Valkey when `redis_backend = "valkey"`. It
  keeps module-owned Secrets the n8n release reads, subject to their inputs and
  caller-owned Secret references, and skips the n8n Helm release (with the
  Ingress, `ScaledObject` and HPA it renders), the supplementary webhook
  Ingress and HPA, both `PodDisruptionBudget`s, the task-runner and
  binary-data ConfigMaps, the image-pull ServiceAccount and the metrics LAN
  Service. You install the chart yourself from the new outputs
  `n8n_helm_values` (sensitive, a list of YAML documents), `n8n_chart_repository`,
  `n8n_chart_version`, `n8n_config_maps` and `n8n_service_account`. In this
  mode `db_password` and `redis_auth_token` are rejected on the `external`
  backends (#233): use `db_password_secret_ref` and
  `redis_auth_token_secret_ref`. An n8n 2.x image tag fails the plan through a
  precondition on `n8n_helm_values`. Setting it to `false` on a running
  deployment uninstalls n8n. Deviations from upstream: the flag is named for the
  workload, not "Kubernetes resources", because here every resource is one;
  the module still calls the Kubernetes API, but namespace creation and
  Secrets depend on their inputs. No example root. See
  [docs/infrastructure-only.md](./docs/infrastructure-only.md).
- Ported from n8n-io/terraform-aws-n8n#206: `n8n_otel_exporter_otlp_headers_secret_ref`
  reads the OTLP header string (`N8N_OTEL_EXPORTER_OTLP_HEADERS`) from a
  caller-managed Kubernetes Secret, rendered into `env.shared` as a
  `secretKeyRef`. The value stays out of Terraform state, the Helm release
  and the chart's env ConfigMaps, where the literal
  `n8n_otel_exporter_otlp_headers` now lands. Mutually exclusive with
  `n8n_otel_exporter_otlp_headers`.
- Ported from n8n-io/terraform-aws-n8n#206: `kubernetes_secret_v1.n8n_task_runner_token`
  (`n8n-task-runner-token`, key `N8N_RUNNERS_AUTH_TOKEN`) and
  `random_password.task_runner_token`, created while
  `n8n_task_runners_enabled = true`, and `kubernetes_config_map_v1.n8n_binary_data`
  (`n8n-binary-data`), created only with
  `n8n_binary_data_mode = "filesystem"`.
- Ported from n8n-io/terraform-aws-n8n#224: `n8n_helm_atomic` (bool, default
  `false`) sets `atomic` on the n8n Helm release. Before this input it was
  always `true`, together with `cleanup_on_fail`, which is now always
  `false`: it ran before the rollback and deleted objects the updated
  Deployments referenced. The Valkey release is not affected and stays atomic. On
  `hashicorp/helm` 3.3.0, a failed first install with `atomic` off is not
  saved to state (hashicorp/terraform-provider-helm#1886); the recovery is
  in `docs/troubleshooting.md`, and `true` is safe for a first install onto
  a new database (it does not undo anything n8n migrated in an existing one).
  See [docs/upgrading-n8n.md](./docs/upgrading-n8n.md#rolling-back).
- `n8n_worker_keda_pause` and `n8n_worker_keda_paused_replica_count` pause
  KEDA on the default worker `ScaledObject` (chart `keda.worker.pause` /
  `pausedReplicaCount`, annotations `autoscaling.keda.sh/paused` and
  `paused-replicas`).
  Workers hold their current count, or the given count, `0` included.
  Rendered only while pause is true, so existing releases see no values
  change. Plan-time warnings fire when pause is set without
  `k8s_keda_installed`, or a held count is set without pause. Ports
  `n8n-io/terraform-aws-n8n#145`.
- **`n8n_task_runner_image_repository`** (default `null`, chart
  `taskRunners.image.repository`). Overrides the task runner sidecar's image
  repository (`n8nio/runners` by default), independently of
  `n8n_image_repository`, so the application and runner images can come from
  different mirrors. Omitted when null. Same bare-repository validation (no
  scheme, tag or digest) as `n8n_image_repository`, whose reference pattern
  now lives in `local.image_repository_regex` and is shared. Ports
  `n8n-io/terraform-aws-n8n#168`. Two new plan-time warnings come with it:
  `check.task_runner_image_repository_requires_task_runners` (set while
  `n8n_task_runners_enabled = false`, so it is ignored) and
  `check.custom_task_runner_repository_needs_an_explicit_tag` (no runner tag
  while `n8n_image_tag` is not a bare version, so the fallback tag is one the
  runner repository is unlikely to publish; quiet on the module's default
  version tag). That second check replaces
  `check.custom_image_tag_needs_a_task_runner_tag` when a custom runner
  repository is set, since the sidecar no longer pulls `n8nio/runners`, so the
  two never fire together. `check.image_pull_secrets_need_a_custom_image` no
  longer warns when only the runner repository is set and task runners are
  enabled.
- `tests/scripts/test-version-drift-constraints.sh`, an offline unit test for
  `tests/scripts/lib/constraints.sh`'s `constraint_accepts()` (this module's
  provider constraints plus the full operator grammar and error cases), with a
  `task drift-constraints` entry in `task ci` and a `drift-constraints` CI job,
  so a change to the drift script's constraint evaluator is exercised on every
  pull request. Ported from n8n-io/terraform-aws-n8n#196 (the evaluator itself
  was already ported).
- Ported from n8n-io/terraform-aws-n8n#222: CI's new `helm-render` job runs
  `tests/scripts/check-n8n-chart.sh`, which renders the module's own values
  (`local.k8s_values_final`, read with `terraform console`) through
  `helm template` against the pinned chart, so a retired, misspelt or
  misplaced key fails the pull request instead of a live apply (chart 2.0's
  values schema is strict). The script already rendered the defaults and
  twenty-odd opt-in scenarios; it now also renders a custom image with pull
  secrets (the module-owned ServiceAccount), caller-managed Secrets with the
  Redis tuning inputs, and a rolling main with extra and init containers.
  `task chart-check` is part of `task ci`, and Helm is pinned as
  `HELM_VERSION` in the workflow. The upstream job extracts its values from
  `terraform test -json` with a second set of mock overrides; this module
  already had the `terraform console` extraction, so it is reused and no
  `tests/helm-render.tftest.hcl` is added. No change for callers.
- `tests/scripts/check-version-drift.sh` verifies `HELM_VERSION` matches the
  Helm v3 SDK used by the root-locked `hashicorp/helm` provider and reports
  `TOFU_VERSION` against its latest release; `docs/versioning.md` lists both
  as checked.

### Changed

- Ported from n8n-io/terraform-aws-n8n#206: **BREAKING: this module's Helm values
  now target the n8n chart's 2.0 input schema** (env as per-component maps,
  [n8n-io/n8n-hosting#250](https://github.com/n8n-io/n8n-hosting/pull/250)),
  with no 1.x compatibility path. Chart 2.0 drops the `config.extraEnv` and
  seven sibling `extraEnv` lists in favour of flat `env.<component>` maps.
  Every environment variable the module passed through `config.extraEnv`
  (`n8n_extra_env`, `n8n_extra_env_from_secret`, and the module's own
  entries) now lands in `env.shared` (main, worker and webhook processor),
  with `N8N_CONCURRENCY_PRODUCTION_LIMIT` in `env.worker` and
  `N8N_RUNNERS_TASK_TIMEOUT` also in `env.taskRunner`. The chart renders
  literal values into one ConfigMap per component (`n8n`, `n8n-main`,
  `n8n-worker`, `n8n-webhook-processor`, `n8n-task-runner`) that each
  container loads with `envFrom`, and keeps `secretKeyRef` values in the
  container's own env list. The values are `local.n8n_env_shared`,
  `local.n8n_env_worker` and `local.n8n_env_task_runner`. Callers can see
  these differences:
  - **More names are rejected at plan.** Chart 2.0 fails the render when an
    env map repeats a name it computes itself, where chart 1.x rendered a
    second entry that won. `EXECUTIONS_TIMEOUT`, `EXECUTIONS_TIMEOUT_MAX`,
    `EXECUTIONS_DATA_PRUNE`, `EXECUTIONS_DATA_MAX_AGE`,
    `EXECUTIONS_DATA_PRUNE_MAX_COUNT`, `N8N_GRACEFUL_SHUTDOWN_TIMEOUT` and
    `N8N_DEPLOYMENT_ARTIFACT` are now reserved. Use `n8n_execution_timeout`,
    `n8n_execution_timeout_max`, `n8n_pruning_enabled`, `n8n_pruning_max_age`,
    `n8n_pruning_max_count` and `n8n_termination_grace_period` instead.
    `N8N_CONCURRENCY_PRODUCTION_LIMIT` is reserved whenever
    `n8n_worker_concurrency` is set or `n8n_execution_concurrency_limit` is
    not `-1`. If you set `EXECUTIONS_DATA_PRUNE = "false"` in
    `n8n_extra_env`, replace it with `n8n_pruning_enabled = false` in the same
    change, or pruning turns on and the next start deletes old executions.
  - **`$(VAR)` references are no longer expanded.** Literal values now reach
    pods through ConfigMap data loaded with `envFrom`, and Kubernetes only
    expands `$(VAR)` in explicit `env[].value` entries. A value such as
    `HTTPS_PROXY = "$(HTTP_PROXY)"` now arrives as that literal text. Write
    the full value instead.
  - **Literal values are readable from ConfigMaps.** Anyone who can read
    ConfigMaps in the n8n namespace can read them, which includes the
    literal `n8n_otel_exporter_otlp_headers`. Use
    `n8n_otel_exporter_otlp_headers_secret_ref` for collector credentials and
    `n8n_extra_env_from_secret` for anything else sensitive. Switching does
    not remove the old value from earlier Terraform state versions or Helm
    release revisions, so rotate credentials you supplied as literals.
  - **`n8n_extra_helm_values` must not set `config.extraEnv`**, which chart 2.0
    retired and fails the render on; the existing plan-time validation now
    names the replacement. An overlay can add or change one variable under
    `env.shared`, `env.worker` or `env.taskRunner`: Helm merges maps.
  - n8n's public editor and webhook URLs are set through the chart's
    `editor.url` and `webhook.url` values, always, instead of through the
    split-ingress `config.extraEnv` entries (`k8s_split_ingress_urls` is
    gone). The addresses n8n hands out are unchanged, including on the
    split-ingress examples.
  - `N8N_PROXY_HOPS`: where the module renders an Ingress, chart 2.0 sets the
    variable itself to `1` on main and the webhook processors and rejects it
    in an env map, so `n8n_proxy_hops` travels through
    `chartEnvOverrides.shared` and `env.worker` there, and through
    `env.shared` otherwise. Every pod type still carries the input's value.
  - Postgres TLS: chart 2.0 computes `DB_POSTGRESDB_SSL_ENABLED`,
    `DB_POSTGRESDB_SSL_CA` and, when false, `DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED`
    from `database.ssl`, and fails the render on a duplicate. The module
    keeps `db_postgresdb_ssl_reject_unauthorized` in `env.shared`, pins
    `database.ssl.rejectUnauthorized = true` while a CA is delivered, and
    omits its own `DB_POSTGRESDB_SSL_ENABLED` entry then
    (`local.n8n_postgres_ssl_env`, `local.postgres_ssl_ca_values`). The
    version gate `local.n8n_chart_renders_postgres_ssl_enabled` is gone:
    every accepted chart renders it.
- Ported from n8n-io/terraform-aws-n8n#206: **BREAKING: default `n8n_chart_version`
  moves `1.21.0` -> `2.0.0` and default `n8n_image_tag` moves `2.49.6` ->
  `3.7.6`**. The chart at the existing `n8n_chart_repository` declares
  `appVersion` `3.4.1`; the module pins the application image independently.
  n8n 3.0 changes the database on its first start,
  so the upgrade is one-way; see "Breaking" above. n8n 3.0 also
  turns on encryption key rotation (main creates a data key in the database
  on its first start, and exits if its database user cannot) and stops
  reading several environment variables. `n8n_chart_version` now rejects a
  chart `1.x` and `2.0.0-rc.N`, and a precondition on `helm_release.n8n`
  rejects an `n8n_image_tag` below 3.0 (or, for a custom image whose tag
  carries no version, an `n8n_task_runner_image_tag` below 3.0). An unset
  `n8n_image_tag` is never checked: the chart's own n8n 3.x applies. Only the
  tag decides, so do not split the chart bump from the n8n bump.
- Ported from n8n-io/terraform-aws-n8n#206: **The task runner token has its own
  Secret.** Chart 2.0 never generates the token and no longer accepts it as a
  value, so `taskRunners.authToken.existingSecret` points at
  `n8n-task-runner-token`. The module-managed core Secret `n8n-secrets`
  carries `N8N_ENCRYPTION_KEY`, plus `N8N_HOST`, `N8N_PORT` and
  `N8N_PROTOCOL` for a rollback to chart `1.x`. See "Breaking" above.
- Ported from n8n-io/terraform-aws-n8n#206: `n8n_worker_concurrency` is nullable
  and defaults to `null` (was `10`): the module then omits
  `queueMode.workerConcurrency`, which is the chart's own default, so workers
  start without a `--concurrency` flag and n8n applies `10`. Chart 2.0
  removed `executions.concurrency.productionLimit`, so a non-`-1`
  `n8n_execution_concurrency_limit` reaches workers as
  `N8N_CONCURRENCY_PRODUCTION_LIMIT` in `env.worker`. A new validation, hosted
  on `n8n_execution_concurrency_limit` (now `nullable = false`), rejects
  setting both at once, because chart 2.0 fails the render when a worker
  gets both. The effective default is unchanged (n8n's `10`).
- Ported from n8n-io/terraform-aws-n8n#206: `n8n_task_runner_python_enabled` keeps
  its meaning but acts on the launcher config the module mounts
  (`task_runners_config.tf`) rather than on the retired
  `taskRunners.nativePythonRunner`. `false` leaves the Python runner out of
  that config; JavaScript is unaffected. The launcher config's JavaScript
  runner now carries `--no-experimental-webstorage`, which the n8n 3.x runners
  image needs, and the allowed environment gains
  `N8N_RUNNERS_GRACEFUL_SHUTDOWN_TIMEOUT` (both runners) and
  `N8N_RUNNERS_SHUTDOWN_FORCE_KILL_MARGIN` (JavaScript).
  `OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS` and `N8N_NATIVE_PYTHON_RUNNER` stay
  rejected by `n8n_extra_env`, as deprecated names
  (`local.n8n_deprecated_env_names`): both are retired, and n8n 3.0 warns
  while either is set.
- Ported from n8n-io/terraform-aws-n8n#206: the reserved names in
  `local.n8n_managed_env_names` that chart 2.0 computes itself are each
  tagged `[chart]` (the chart rejects the name in an env map too) or
  `[module]` (only the module's plan-time guard does). Values chart 2.0
  removed, and fails the render on, are no longer sent:
  `database.useExternal`, `redis.useExternal`, `taskRunners.nativePythonRunner`
  and `taskRunners.broker.listenAddress`. The chart's `s3` block is not sent at
  all, because `s3.enabled` already defaults to false.
- Ported from n8n-io/terraform-aws-n8n#206: docs follow the chart. `n8n_webhook_hpa_*`
  descriptions no longer promise a `behavior` block on the chart's own HPA:
  the chart's template has none, so
  `n8n_webhook_hpa_scale_up_stabilization_window_seconds` takes effect only on
  the HPA this module creates on the KEDA path, as it always did.
  `docs/helm-chart-coverage.md` is rewritten against chart `2.0.0`.
- Ported from n8n-io/terraform-aws-n8n#206: the chart checks follow chart 2.0.
  `tests/scripts/check-n8n-chart.sh` is rewritten for the ConfigMap env model
  (each scenario renders once, and the assertions read the rendered
  ConfigMaps and Deployments), asserts that no container gets one variable
  from two sources, and re-measures the `[chart]` and `[module]` tags on
  `local.n8n_managed_env_names`, so a chart bump cannot leave a stale tag.
  `check-n8n-chart.sh`, `check-helm-chart-coverage.sh` and
  `chart-values-diff.sh` accept `N8N_CHART_DIR` to use a local chart.
  `tests/scripts/smoke-test.sh` runs a JavaScript Code node, and a Python
  one unless the launcher config lists no Python runner or
  `SMOKE_SKIP_PYTHON=true`, on the workers' runner sidecar, which exercises the
  task runner token. `scripts/check-inputs-reach-workload.py` recognizes names
  emitted as map keys (`NAME = ...`). The smoke test also retries deleting its
  workflow: n8n 3.x unpublishes asynchronously, so a delete right after the
  deactivate can answer 409, which used to leave `__smoke-test__` behind while
  the script reported it deleted.
- Ported from n8n-io/terraform-aws-n8n#224: **The n8n Helm release is no longer
  atomic by default.** See `n8n_helm_atomic` under Added.
  `docs/troubleshooting.md` and `docs/postgresql-tls.md` now describe both
  settings.
- Ported from n8n-io/terraform-aws-n8n#224: **`n8n_task_runner_timeout` now
  defaults to `null`** (was `300`). The module then sends no
  `N8N_RUNNERS_TASK_TIMEOUT`, and n8n's own default applies: 60 seconds on
  n8n 3.x. Set `300` to keep the old limit. When it is set, the value goes to
  both `env.shared` and `env.taskRunner`, because the runner sidecar applies
  the limit too and `env.shared` does not reach it.
- CI gates markdownlint (new `markdownlint` job, `markdownlint-cli` pinned by
  `MARKDOWNLINT_VERSION`, same files and `.markdownlint.jsonc` as `task
  markdown`). Port of
  [terraform-aws-n8n#128](https://github.com/n8n-io/terraform-aws-n8n/pull/128),
  except that the 15 errors the lint had accumulated while it was local-only
  are fixed at the source instead of being wrapped in
  `markdownlint-disable`: `<cluster>-app`, `<prefix>:...`, `<tag>` and
  `<unknown>` placeholders in `variables.tf` and `outputs.tf` descriptions
  are now backticked, URLs in them are autolinks, and `README.md` is
  regenerated; the ordered list in `AGENTS.md`, the unlabelled fence in
  `docs/operations.md` and the unspaced fence in `README.md` are fixed
  directly. Descriptions only: no behaviour change.
- `tests/scripts/check-checkov.sh` runs a second checkov pass over the module
  root with `tests/checkov/opt-in.tfvars`, which turns on the default-off
  resource-gating toggles (`metrics_lan_expose`, `cnpg_lan_expose`,
  `n8n_extra_ca_pem`, `n8n_image_pull_secrets`), plus
  `n8n_metrics_enabled = true`, and fails if the pass does not reach
  `kubernetes_service_v1.n8n_main_metrics_lan[0]`,
  `kubernetes_service_v1.cnpg_lan[0]` and `kubernetes_secret.n8n_ca_bundle`.
  The ServiceAccount is not asserted because checkov 3.4.7 reports it
  unindexed with and without its toggle, so its presence does not prove the
  opt-in path was evaluated. checkov resolves a toggle-gated resource
  differently from an always-on one, so a green default scan said nothing
  reliable about what the toggles turn on; no new finding. The
  script also strips every `TF_VAR_*` from checkov's environment, since an
  exported one made upstream's checkov 3.3.20 ignore `--var-file`. Port of
  [terraform-aws-n8n#130](https://github.com/n8n-io/terraform-aws-n8n/pull/130)
  (generic part; the redis exporter it hardened has no counterpart here) and
  [#199](https://github.com/n8n-io/terraform-aws-n8n/pull/199).
- The `terraform apply` quickstart in each `examples/homelab*` README now
  passes `-compact-warnings`, which shortens the kubernetes provider's
  "Deprecated Resource" warnings on the unversioned `kubernetes_secret`
  resources (see "`kubernetes` provider requirement" in
  `docs/upgrading-n8n.md`) to one-line summaries. It shortens every other
  warning too, so `examples/homelab/README.md` says to rerun without it to
  read one, and `docs/upgrading-n8n.md`'s plan and apply steps now say to
  run without it and to review the warnings. Port of
  [terraform-aws-n8n#143](https://github.com/n8n-io/terraform-aws-n8n/pull/143).
- The single-instance code path from `tests/scripts/smoke-test.sh` (the
  SQLite PVC check, the main-pod task runner sidecar and Python runner
  checks, and the JS + Python execution workflow), the `DEPLOY_MODE`
  variable, and every mode branch. This module always deploys queue mode,
  so that branch tested a topology it never creates, and a broken
  deployment missing its `n8n-worker` Deployment was silently tested as
  that other topology instead of failing. The script now has one code path
  and fails when `n8n-worker` is absent, reporting a real `NotFound` as a
  missing Deployment and any other `kubectl` error verbatim. Ported from
  `n8n-io/terraform-aws-n8n#152`.
- `n8n_worker_keda_min_replicas = 0` is accepted again, for scale-to-zero on
  the KEDA path. **This reverses the earlier rule that the input must be
  `>= 1`**, and it is rejected without `k8s_keda_installed = true` because the
  chart's CPU HPA cannot scale to zero. `queueMode.workerReplicaCount` and
  `hpa.worker.minReplicas` are floored with `max(1, ...)` so the chart still
  renders the worker Deployment and `ScaledObject`, while
  `keda.worker.minReplicaCount` carries the raw `0`. The default of `1`
  renders unchanged. Ports `n8n-io/terraform-aws-n8n#149`.
- The plan-time node-capacity check counts the paused replica count in place
  of `n8n_worker_keda_max_replicas` while it is larger and pause is on
  (`n8n-io/terraform-aws-n8n#188`), and the CNPG connection-budget check does
  the same (`n8n-io/terraform-aws-n8n#185`).
- `n8n_extra_env` and `n8n_extra_env_from_secret` now reject the deprecated
  names `N8N_AVAILABLE_BINARY_DATA_MODES`, `WEBHOOK_URL`,
  `OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS` and `N8N_NATIVE_PYTHON_RUNNER` at plan
  time (`local.n8n_deprecated_env_names`), ported from
  `n8n-io/terraform-aws-n8n#160`. n8n ignores all four and logs a deprecation
  warning on every start while one is set, so the error says to remove the
  entry (`n8n_webhook_url` replaces `WEBHOOK_URL`, which the module renders as
  `N8N_WEBHOOK_URL`). The last two are the names chart 2.0 and n8n 3.0 retired;
  they were reserved while no module input or chart value owned them, and
  moved here because "use the typed input" was the wrong advice for them. The
  s3 half of upstream's change needs nothing: chart 2.0 has no `s3` block and
  the module sends none.
- CI shards the root test suite. `tests/defaults.tftest.hcl` (614 runs, 35 to
  60 minutes in one job, enough to hit the runner's 60-minute cap) is split by
  concern into `tests/workload.tftest.hcl`, `tests/data-and-scaling.tftest.hcl`,
  `tests/pods-and-pooler.tftest.hcl` and `tests/chart-and-env.tftest.hcl`, each
  with its own `mock_provider` and `variables` header, and the `test`,
  `test-floor` and `test-opentofu` jobs run one shard per matrix entry with
  `-filter`, in parallel. Their root check names change from `(.)` to
  `(. / <shard>)`. `tests/scripts/test-shards.sh` holds the shard map and a new
  `test-shards` job (and `task test-shards`) fails when a root test file is in
  no shard. `task test` still runs every file. No run was added, removed or
  renamed.

### Fixed

- `tests/scripts/check-version-drift.sh` sends `Authorization: Bearer` with
  the workflow's per-run `GH_TOKEN` (or `GITHUB_TOKEN`) on its
  `api.github.com` lookups, only when set, so shared runners stop hitting
  GitHub's unauthenticated rate limit. Ported from
  n8n-io/terraform-aws-n8n#232 (the PyPI checkov half was already ported).
- `tests/scripts/check-version-drift.sh` requests the n8n chart's GHCR
  `tags/list` with `?n=1000` and reports an `ERROR` when the response still
  carries a `Link` pagination header, since a truncated list could hide the
  newest release. Ported from n8n-io/terraform-aws-n8n#191 (the paginated
  half; the rest of that change was already ported).
- **`tests/scripts/smoke-test.sh` fails on missing workers and failed queue executions.**
  An execution still `new` or `waiting` when the polls run out, or whose
  status the API never returned, now fails instead of warning (an empty
  execution list still warns, since
  `n8n_executions_data_save_on_success = "none"` deletes successful runs);
  a missing or unreadable `n8n-worker` is reported once and the checks that
  need a worker skip with "reported above"; the runner check counts only
  `task offer` or `[runner:js|py]` log lines, not "Waiting for task
  broker"; a missing Python is a preflight error instead of a silent skip
  of the API and execution checks; a failing `kubectl get scaledobject` is
  reported instead of aborting the script under `set -e`; and the queue
  workflow now runs a JS Code node when the worker runner sidecar exists
  and a Python Code node when the worker runner sidecar's mounted launcher
  config lists Python, or always when no ConfigMap is mounted (the default
  runner image runs Python; set `SMOKE_SKIP_PYTHON=true` for an image without
  it). An info line says when Python is not exercised. A not-Ready worker
  `ScaledObject` already failed here and still does.
  Ported from `n8n-io/terraform-aws-n8n#155`; its multi-main leader check
  has no counterpart because this module never runs multi-main.
- `tests/scripts/smoke-test.sh` selected each Deployment's pods with
  `app.kubernetes.io/component=n8n-main` (and `n8n-worker`,
  `n8n-webhook-processor`), but the chart labels them `main`, `worker` and
  `webhook-processor`, so its unhealthy-pod warning matched nothing and could
  never fire. It now derives the label value from the Deployment name.
- `n8n_image_pull_secrets`, `n8n_credentials_overwrite_secret_ref.name`,
  `n8n_extra_env_from_secret[*].secret_name` and
  `n8n_otel_exporter_otlp_headers_secret_ref.name` now require each
  dot-separated Secret-name label to be 63 characters or fewer. This is a
  stricter module contract; Kubernetes' Secret-name validation still allows
  names up to 253 characters total. `n8n_dns_config.searches` entries now
  require DNS labels to be 63 characters or fewer. Ported from
  n8n-io/terraform-aws-n8n#127. The 63-character Secret-name rule applies to
  the four inputs listed above; other Secret references are unchanged.
- The capacity model (`n8n_peak_cpu_request_millis` and the warning's
  breakdown) no longer counts a task-runner sidecar on the main pod, ported from
  `n8n-io/terraform-aws-n8n#142`. This module always runs queue mode, where
  the chart renders the sidecar on workers only
  (`n8n.mainTaskRunnersEnabled` is `taskRunners.enabled and not
  queueMode.enabled`; read off chart 2.0.0). At the defaults the modelled peak drops 200m, 10600m to 10400m, so
  a cluster that sat just over the old figure no longer warns. A chart
  prerelease keeps the conservative main allowance. Nothing on
  the cluster changes.
- **Both image repository inputs apply Docker's 255-character limit to the
  repository path, not the whole string.** Docker measures the path after
  normalizing the reference (`distribution/reference` v0.6.0): the registry
  host does not count, and a single-component Docker Hub name counts an
  implicit `library/` prefix. A path of up to 255 characters behind a registry
  host is now accepted, and a bare name of 248 to 255 characters, which Docker
  could never pull, is now rejected at plan time. The limit is a validation of
  its own with its own message.

## [0.5.1], Live-validation follow-ups

Documentation only: no input, output, resource or default changes, so
upgrading from 0.5.0 produces an empty plan.

### Changed

- `examples/homelab-ai-assistant` README now installs the sandbox from its
  published OCI chart (`oci://ghcr.io/n8n-io/n8n-sandbox-service/n8n-sandbox-service`,
  pinned `0.19.0`) instead of cloning the upstream repository. It used to
  say the chart had no published repository, which stopped being true.
  Verified live against module 0.5.0 on Talos. `docs/ai-assistant.md`
  carried the same stale claim and is corrected too.
- The 0.5.0 notes below said merging the supplementary webhook `Ingress`
  with the chart's own by host was untested on a live cluster. It has since
  been verified on Talos with ingress-nginx: all seven webhook prefixes,
  including `/webhook-waiting-slack` and `/webhook-waiting-telegram`, reach
  the webhook processor, and `/rest/*` still reaches main.

## [0.5.0], The drain-safety round

Two breaking changes to the n8n chart stack, both verified live:
`valkey_chart_version`'s default moves `0.12.0` -> `1.0.0`, which renames
the Helm values this module sets (`dataStorage.*` -> `persistence.*`,
`valkeyConfig` -> `extraConfig`) and restarts the Valkey pod once on the
next apply, the same brief queue outage any chart-driven Valkey restart
causes (see "Valkey restarts during the upgrade" in
`docs/upgrading-n8n.md` for the measured order of magnitude); and
`n8n_chart_version` / `n8n_image_tag` move `1.17.0` / `2.44.5` -> `1.21.0` /
`2.49.6`, rolling every n8n pod for a Helm upgrade plus a new application
image, applied in place against a live Talos deployment with all pods
Ready and a production webhook executed by a worker afterward.
Two new `PodDisruptionBudget`s, `n8n_webhook_pdb_enabled` and
`n8n_worker_pdb_enabled` (both on by default), cap concurrent voluntary
evictions at 1 for the webhook processor and worker Deployments, which
the chart's own budget never covered since it only guards `main`;
protection is real at the default webhook floor of 2 replicas but needs
the worker's own floor (`n8n_worker_keda_min_replicas`, default `1`)
raised to 2 or more before the worker budget protects anything. A new
`kubernetes_ingress_v1.n8n_webhook_supplementary` routes the Slack and
Telegram human-in-the-loop callback paths the chart's own webhook
`Ingress` was missing, so waiting executions should resume instead of
falling through to main; merging the two `Ingress` objects by host is
untested on a live cluster and assumes a controller that merges them,
as ingress-nginx (the module's default) does. The n8n image bump
is still governed by [docs/upgrading-n8n.md](./docs/upgrading-n8n.md#before-bumping):
an existing deployment several versions behind this pin should read the
breaking-changes docs for every major version crossed and back up first
before applying, the same as any n8n version bump. Before upgrading,
also read `docs/upgrading-n8n.md`'s "New PodDisruptionBudgets" and
"Valkey chart `0.12.0` -> `1.0.0`" sections if you run your own PDBs or
set the Valkey values this module renders yourself.

### Added

- `n8n_webhook_pdb_enabled` and `n8n_worker_pdb_enabled` (both default
  `true`) create `kubernetes_pod_disruption_budget_v1` resources with
  `maxUnavailable = 1` for the webhook processor and default worker
  Deployments. The n8n chart (1.21.0, the pinned version) renders a
  PodDisruptionBudget for the main pods only, and only when main runs more
  than one replica (n8n-io/n8n-hosting#228), which this module never does, so
  without these a voluntary node drain (a Talos node upgrade,
  cluster-autoscaler scale-down, `kubectl drain`) could stop every webhook
  processor, or the only worker, in the same second. With
  `n8n_webhook_hpa_min_replicas = 1` the webhook budget likewise permits
  evicting the only processor, so it protects nothing until that floor is
  two or more; the default of 2 already clears it. Port of
  [terraform-aws-n8n#205](https://github.com/n8n-io/terraform-aws-n8n/pull/205)
  (and [terraform-azurerm-n8n#92](https://github.com/n8n-io/terraform-azurerm-n8n/pull/92)),
  minus the AWS Load Balancer Controller part, which this module has no
  equivalent of. `maxUnavailable` rather than `minAvailable`, for the same
  reason `cnpg_pdb_enabled` gives for a single-instance CloudNativePG
  cluster: `minAvailable = 1` on a one-replica Deployment blocks every
  voluntary eviction and stalls drains. At the default
  `n8n_worker_keda_min_replicas = 1` the worker budget therefore protects
  nothing until KEDA (or the CPU HPA) runs two or more workers.
  Existing deployments gain
  both budgets on the next apply (two new resources, no Helm diff). Set
  either to `false` to manage your own. See
  [docs/upgrading-n8n.md](./docs/upgrading-n8n.md#new-poddisruptionbudgets-for-the-webhook-processor-and-worker)
  for the upgrade check against budgets you may already run.
- `tests/scripts/check-webhook-routes.sh` (`task webhook-routes`), ported
  from n8n-io/terraform-aws-n8n#216: compares `n8n_webhook_path_prefixes` in
  `locals.tf` with the routes n8n registers in its
  `if (this.webhooksEnabled)` block, at the version `n8n_image_tag` pins.
  The list is written by hand and was wrong once already (the Slack and
  Telegram callback paths above), and a mocked `terraform test` never looks
  at n8n, so the runs that pin the list cannot notice a route n8n adds. It
  fails both ways: a route no entry covers, and an entry that covers no
  route. `tests/scripts/test-check-webhook-routes.sh` tests the script
  offline and runs on every pull request as the new `webhook-routes` CI job;
  the live check itself reaches `raw.githubusercontent.com` and is not
  CI-gated, the same as `check-n8n-chart.sh` and
  `check-helm-chart-coverage.sh`, so run it by hand before bumping
  `n8n_image_tag` (see
  [docs/upgrading-n8n.md](./docs/upgrading-n8n.md#bumping)). No change for
  callers: no input, output or resource changes.

### Fixed

- Route n8n's Slack and Telegram human-in-the-loop callbacks,
  `/webhook-waiting-slack` and `/webhook-waiting-telegram`, to the webhook
  processors (ported from n8n-io/terraform-aws-n8n#212). They are sibling
  paths of `/webhook-waiting`, not sub-paths, so neither the chart's webhook
  `Ingress` nor a `Prefix` rule for `/webhook-waiting` matched them. The
  clicks fell through to `/`, reached the main pods, which run with
  production webhooks disabled, and the waiting execution never resumed.
  `n8n_webhook_path_prefixes` now lists both, so the split-ingress examples
  and any `create_ingress = false` caller iterating it pick them up, and the
  module renders `kubernetes_ingress_v1.n8n_webhook_supplementary`
  (`n8n-webhook-processor-supplementary`) for the prefixes the chart's own
  webhook `Ingress` leaves out. The next `apply` after upgrading creates that
  new `Ingress`; its merging with the chart's own webhook `Ingress` by host is
  untested on a live cluster, and assumes an ingress controller that merges
  separate `Ingress` objects per host, as ingress-nginx (the module's
  default) does. `tests/scripts/check-n8n-chart.sh` now fails when the
  chart's routed set changes in either direction.
- **`db_postgresdb_ssl_ca_pem` now measures its 131,050-byte limit in UTF-8
  bytes after trimming, not characters** (mirrors n8n-io/terraform-aws-n8n#215).
  Terraform's `length()` counts a CRLF line break once, so a bundle saved
  with Windows line endings could pass the plan and then fail every main,
  worker, and webhook-processor container with `argument list too long`.
  CRLF line endings now count two bytes per line break. The ASCII-only rule
  that stood in for a byte count is removed: the module now checks only the
  PEM framing and the size, so non-ASCII text inside the bundle, such as a
  label line between certificates, is accepted. It does not parse the
  certificates; n8n does that when it connects. Upgrade note: a CRLF bundle
  near the limit that used to plan now fails the plan. Convert it to LF line
  endings, trim it, or remove it.
- `tests/scripts/smoke-test.sh`'s preflight no longer requires cluster-admin
  to confirm connectivity. `kubectl cluster-info` lists Services in the
  `kube-system` namespace to build its printed summary, which needs
  access in a namespace the deployment's own identity is not scoped to,
  so the preflight failed with a Forbidden error on a healthy, reachable
  deployment even though every later check in the script only touches
  the deployment's own namespace. It now checks `kubectl auth can-i get
  pods -n "$NAMESPACE"` instead, which targets the SelfSubjectAccessReview
  API: every cluster grants that by default (the `system:basic-user`
  ClusterRoleBinding), though custom RBAC can remove it, so this
  preflight can still be Forbidden on a cluster that has done so despite
  the identity otherwise having pod access. A "no" and a transport
  failure both still exit non-zero and print the same combined hint
  (stdout/stderr are discarded, so the two are not told apart), which is
  no worse than before. The following "Namespace exists" check still
  runs `kubectl get namespace "$NAMESPACE"` unchanged: Namespace is a
  genuinely cluster-scoped resource type (no namespace of its own to be
  "in"), so this needs the identity to carry a `get` grant naming that
  one namespace specifically (only a ClusterRoleBinding can grant access
  to a cluster-scoped type at all), a narrower ask than cluster-info's
  but still a cluster-scoped one. The "No default StorageClass" check
  hits a stricter version of the same cluster-scoped-type gap: it lists
  every StorageClass with no name filter, and `list` has no resource
  name to check a `resourceNames` restriction against, so it needs a
  plain cluster-wide `list` grant on the type with no way to narrow it.
  It now reports skipped rather than a false warning when that list is
  Forbidden, instead of silently treating "could not list" the same as
  "none is default". Verified against a live deployment whose identity
  carries exactly that narrower RBAC shape (`get` on its own Namespace,
  nothing on StorageClasses or kube-system): 0 failures, 0 warnings, 2
  skipped (the StorageClass permission gap and the optional load test).

### Changed

- `.github/workflows/version-drift.yml` (contributor tooling) keeps one
  tracking issue, identified by its exact title; a `version-drift` label is
  added to it when missing, so other issues are never mistaken for the
  tracker. It comments only when the set of `DRIFT:`/`ERROR:` lines changes
  (it used to edit the body silently every week with no comment at all),
  closes the issue when a report is clean, and reopens it when the findings
  change while it is closed instead of opening a duplicate. Closing the
  issue by hand while the findings stay the same is respected: later
  reports only refresh the body. The decision lives in
  `tests/scripts/drift-issue-sync.sh`, whose offline self-test runs via
  `task version-drift`.
- CI toolchain pins bumped to close out part of the weekly version-drift
  report (issue #66): `TF_VERSION` `1.17.0` -> `1.17.2`, `TFLINT_VERSION`
  `v0.64.0` -> `v0.66.0`. Both are patch-safe: no plan-time diff, no new
  tflint findings.
- `terraform-docs` CI pin (`TERRAFORM_DOCS_VERSION`) bumped `v0.24.0` ->
  `v0.25.1` to match the brew default, with the matching mention in
  `AGENTS.md` updated (issue #66). `terraform-docs --output-check .` renders
  every README (root, all examples, both submodules) identically at the new
  version, so no generated file changed.
- `CHECKOV_VERSION` bumped `3.3.30` -> `3.4.7` (issue #66). Re-scanned with
  checkov 3.4.7 installed in a scratch venv: still 15 passed / 0 failed /
  0 skipped, identical to the 3.3.30 baseline, so no new findings to
  triage. `.checkov.yaml`'s own re-verification comment and pass count are
  refreshed to match.
- **`n8n_chart_version` default bumped `1.17.0` -> `1.21.0`, `n8n_image_tag`
  default bumped `2.44.5` -> `2.49.6`** (issue #66). An unpinned caller's
  next apply rolls every n8n pod: a Helm upgrade for the chart plus a new
  application image. Diffed every version's `values.yaml`,
  `values.schema.json` and `templates/` directly: `1.17.0` -> `1.20.0`'s
  only real chart changes are additive, `keda.worker.advanced` /
  `keda.webhookProcessor.advanced` (a new `spec.advanced` passthrough this
  module does not set) and a telemetry-only `config.deploymentArtifact`
  key, verified with `tests/scripts/chart-values-diff.sh 1.20.0` (run
  from the prior commit, before that pin moved); `1.20.0` -> `1.21.0`
  changes nothing at all in `values.yaml`, `values.schema.json` or any
  template, only `Chart.yaml`'s own `appVersion` and image tags, verified
  the same way (`tests/scripts/chart-values-diff.sh 1.21.0`, run against
  the `1.20.0` pin before this bump; that script only compares
  `values.yaml`, so `templates/` and `values.schema.json` for this leg
  were a manual `helm pull --untar` of both versions and `diff -rq`).
  The chart's appVersion moves `2.44.5` ->
  `2.48.5` -> `2.49.6` across the two bumps; this module's own
  `n8n_image_tag` pin goes one step further at the first stop (`2.48.8`
  against the chart's own `2.48.5`) and lands matching the chart's own
  appVersion exactly at the second (`2.49.6` both). The module's seven
  webhook path prefixes, the main-PDB chart gate, every worker probe and
  the task-runner sidecar placement are all unchanged across the full
  span, verified by `tests/scripts/check-n8n-chart.sh` (its expected
  `appVersion` literal bumped to `2.49.6` to match, with no change to
  what it asserts) and `tests/scripts/check-helm-chart-coverage.sh`
  against chart `1.21.0`; a manual comparison of n8n's own
  `packages/cli/src/abstract-server.ts` at `2.44.5` and `2.49.6` found
  the identical route set, and `tests/scripts/check-webhook-routes.sh`
  (which only checks the currently pinned tag) confirms the module's
  seven prefixes cover exactly what `2.49.6` registers, and
  `packages/cli/src/commands/worker.ts`'s concurrency logic is unchanged
  between `2.48.8` and `2.49.6`. n8n 2.45.0 turned the durable scheduler
  on by default, which changes when interval-based schedules fire (see
  `docs/upgrading-n8n.md`), but nothing about chart values, webhook
  routing, task-runner, or worker-concurrency behavior across any of the
  releases in this span. See `docs/helm-chart-coverage.md` and
  `docs/upgrading-n8n.md` for the full bump writeups.
- **`valkey_chart_version` default bumped `0.12.0` -> `1.0.0`** (issue #66).
  An unpinned caller's next apply rolls the Valkey Deployment once
  (`deploymentStrategy = "Recreate"`, a brief queue outage; see
  `docs/upgrading-n8n.md`). 1.0.0 renames the keys this module sets:
  `dataStorage.enabled` / `.requestedSize` / `.className` to
  `persistence.enabled` / `.size` / `.storageClass`, and `valkeyConfig` to
  `extraConfig`; the chart refuses to render the old keys, so
  `redis_valkey.tf` now emits the new names. Verified with `helm template`
  against both chart versions: the PVC name, Deployment name, its label
  selector, and Service name are unchanged, so an existing PVC is kept
  across the upgrade. The chart's own container names change to `valkey` /
  `init` / `metrics`, and a readiness probe is now enabled by default;
  neither needs a module change. This migration was already run against a
  live homelab deployment Terraform adopted (the `n8n-redis` release),
  which confirms the PVC survives the rename in practice, not only in
  `helm template`. See `docs/upgrading-n8n.md` for the full writeup.

## [0.4.1], The namespace rename

Finishes a change `0.4.0` described but did not contain: the namespace rename
to `kubernetes_namespace_v1` behind `moved` blocks, which merged after the
`0.4.0` tag. It raises the `hashicorp/kubernetes` floor to `3.3`, so a caller
who pins the provider lower in their own root module must raise it before
taking this version. A plan on an existing deployment shows the namespace as
moved, with no destroy, provided an example-owned namespace has first had the
`terraform state mv` documented in its `storage.tf` and
`docs/upgrading-n8n.md`; without it the plan destroys and recreates the
namespace.

### Changed

- **`kubernetes_namespace.n8n` renamed to `kubernetes_namespace_v1.n8n`**
  (root module and the `storage.tf` of all seven examples), each behind a
  `moved` block, and the `hashicorp/kubernetes` constraint raised
  `~> 3.0` -> `~> 3.3` in the root and all seven examples. 3.3.0 is the first
  release where `kubernetes_namespace_v1` implements move-state
  (terraform-provider-kubernetes#2979); earlier 3.x releases fail the `moved`
  block with `Move Resource State Not Supported`, which is why the rename was
  deferred. The four `kubernetes_secret` resources stay unversioned: that
  provider has no move support for them yet (#2812 stays open), so their
  "Deprecated Resource" warnings remain. **Effect on an existing deployment:**
  the plan shows the namespace as moved with no destroy. Explicitly empty
  `metadata` maps may show a one-time in-place update. An example-owned
  namespace that still needs the `state mv` documented in its `storage.tf`
  must run it before upgrading, because `state mv` cannot change a resource's
  type; see `docs/upgrading-n8n.md`. A caller who pins `kubernetes` below
  `3.3.0` in their own root module must raise it first.

- README badges for the Terraform and OpenTofu registries, the latest
  release, CI and the license. The registry pages show them from this tag on.

## [0.4.0], The chart 1.17.0 round

Moves the pinned n8n Helm chart from `1.10.0` to `1.17.0` (n8n `2.44.5`) and the
Kubernetes provider to the `~> 3.0` line, with a sweep of new tuning inputs and
bug fixes. Several things change a running deployment on the next apply, among
them: n8n upgrades and runs database migrations (back up the database and pin
`n8n_image_tag` first if you want a chart-only change), every worker rolls onto
HTTP health probes and takes longer to become Ready, the Valkey pod is
replaced in place (a short Redis outage that restarts the n8n pods), the worker pool
drops to one replica until the autoscaler restores the floor, the
module-managed MCP Ingress is destroyed (the chart's own webhook Ingress now
routes `/mcp`), and `n8n_execution_concurrency_limit` now defaults to `-1`.
`N8N_RUNNERS_ENABLED` and the `n8n_runners_enabled` input are removed. The
smoke test's new `SMOKE_RESOLVE_IP` takes an IP literal only: resolve a
load-balancer hostname first and pass the address. See
`docs/upgrading-n8n.md` for the measured disruption. Verified live on the Talos
lab (`examples/homelab-ai-assistant`, in-cluster Postgres and Valkey, KEDA):
chart `1.17.0`, n8n `2.44.5`, all pods Ready with zero restarts, smoke test
passing, an execution run by a worker and not main.

### Added

- `tests/scripts/smoke-test.sh`: `SMOKE_RESOLVE_IP` setting that routes every
  request the script makes to a given address while keeping the real `Host`
  header and TLS SNI. Needed when the hostname is a real public record in
  front of the cluster, for example the Cloudflare examples' proxied CNAMEs
  to a tunnel, and the editor Ingress carries an IP allowlist: without it,
  requests reach the allowlist from the tunnel's egress address instead of
  the caller's network and a healthy deployment fails with a plain 403.
  Unset by default, which changes nothing. The `/healthz` and API checks
  also print a hint toward this setting when they see a 403.
- `valkey_helm_timeout` (number, seconds, default `600`): seconds Terraform
  waits for the Valkey Helm release to converge, only used when
  `redis_backend = "valkey"`. The default matches the literal
  `helm_release.valkey` carried before this input existed, so a deployment
  that leaves it unset renders unchanged. Raise it independently of
  `n8n_helm_timeout` on storage where the Valkey PVC binds slowly (a
  `WaitForFirstConsumer` class with no provisioner left the PVC Pending into
  the timeout).
- `n8n_pruning_enabled` (bool, default `true`): whether n8n deletes old
  execution records on a schedule, rendered as the chart's
  `executions.pruning.enabled`. True matches today's hardcoded value, so a
  deployment that leaves it unset renders unchanged. Set `false` to retain
  every execution indefinitely; `n8n_pruning_max_age` and
  `n8n_pruning_max_count` keep rendering so the policy resumes unchanged if
  pruning is switched back on.
- `n8n_pruning_hard_delete_buffer`, `n8n_pruning_hard_delete_interval` and
  `n8n_pruning_soft_delete_interval` (numbers, default `null`): the chart's
  `executions.pruning.hardDeleteBuffer` / `hardDeleteInterval` /
  `softDeleteInterval`, rendered as `EXECUTIONS_DATA_HARD_DELETE_BUFFER` /
  `EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL` /
  `EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL`. Left null (the default), the
  module omits all three keys, so the chart's own defaults
  (1 hour / 15 minutes / 60 minutes) keep applying exactly as they always
  have; the deployment this fills a gap for had never had a way to tune this
  cadence at all. Each is a whole-number-of-at-least-1 validation, matching
  the chart's own truthiness gate: a `0` would silently omit the env var
  rather than mean "no buffer" or "no interval".
- `n8n_payload_size_max` (number, MiB, default `null`): wires
  `N8N_PAYLOAD_SIZE_MAX` on every pod type and, when set, derives the
  Ingress `proxy-body-size` annotation from the same value plus 2 MiB of
  multipart-framing headroom, so n8n's own limit and the proxy's cannot
  disagree. Left null (the default), nothing changes: the env var stays
  omitted and the annotation stays at its original `32m` literal.
- `ingress_proxy_body_size` output: the same derived body-size string, for
  `create_ingress = false` callers to put on their own Ingress instead of a
  literal that can drift from `n8n_payload_size_max`.
- Validation added to `k8s_ingress_host` (FQDN shape), `n8n_chart_repository`
  / `valkey_chart_repository` (reject a trailing slash), `n8n_timezone`
  (IANA shape), `n8n_execution_timeout` / `n8n_execution_timeout_max` /
  `n8n_pruning_max_age` / `n8n_pruning_max_count` /
  `n8n_task_runner_auto_shutdown_timeout` /
  `n8n_task_runner_request_timeout` / `n8n_helm_timeout` /
  `cnpg_instances` / `db_postgresdb_pool_size` /
  `n8n_webhook_hpa_scale_up_stabilization_window_seconds` /
  `n8n_compression_max_decompressed_size_bytes` /
  `n8n_compression_max_zip_entries` (whole-number floors),
  `n8n_binary_data_path` (reject a trailing slash),
  `valkey_chart_version` (exact SemVer), `cnpg_storage_size` /
  `valkey_storage_size` (Kubernetes quantity shape), `cnpg_database_name` /
  `cnpg_database_owner` (unquoted Postgres identifier shape), and
  `n8n_python_stdlib_allow` (rejects the wildcard mixed with named modules,
  which the Python runner's own parser refuses to start on). Every current
  default already satisfies its own new rule, so this only changes when an
  already-broken value fails: at plan time with a clear message instead of
  later, at apply or inside the chart's own JSON-schema validation.

- [`docs/shared-responsibility.md`](./docs/shared-responsibility.md): one
  table collecting every caller-owned piece (cluster, ingress controller,
  cert-manager, the CNPG operator, KEDA, `StorageClass`, metrics-server, DNS,
  secrets and Terraform state, backups, upgrades, monitoring), pulled
  together from `AGENTS.md` and the README.
- [`docs/build-time-decisions.md`](./docs/build-time-decisions.md): inputs
  that can't change, or that change disruptively, after the first apply
  (namespace name, `postgres_backend` / `redis_backend`, CNPG storage size
  and class, the CNPG Postgres major version, the n8n encryption key, binary
  data mode, and the n8n domain), each verified against the resources and
  variable validations that produce the effect.
- [`docs/versioning.md`](./docs/versioning.md): the inventory of every
  pinned version this module carries (Terraform providers, the CI
  toolchain, the n8n and Valkey charts, the n8n application image, the
  CloudNativePG Postgres image), the bump tiers (patch-safe,
  minor-required, verification-required), and what the automated drift
  report can and cannot see. Ported from
  `terraform-aws-n8n/docs/versioning.md`, trimmed to what this module
  actually pins now that it has no cloud account and no cluster of its own.
- `tests/scripts/check-version-drift.sh` (`task version-drift`): reports
  every pin behind upstream as `DRIFT`/`OK`/`ERROR`, reusing
  `tests/scripts/lib/constraints.sh`'s Terraform constraint evaluator.
  Checks the five root Terraform providers plus the two example-only ones
  (`cloudflare`, `godaddy-dns`), the CI toolchain (terraform, tflint,
  terraform-docs, checkov), the n8n Helm chart (ghcr.io's anonymous tag
  list), the Valkey chart (`valkey-io/valkey-helm`'s index.yaml), the n8n
  application version (`n8n_image_tag` against `n8n-io/n8n`'s own
  releases), and `cnpg_postgres_image_tag`'s floating major tag (reported
  as the minor it currently resolves to, not as drift, since it tracks
  upstream automatically). Report-only: never bumps anything, and exits 0
  unless a required tool (curl/jq/python3) is missing. A new weekly
  `.github/workflows/version-drift.yml` runs it and syncs the result to a
  single tracking issue, the same pattern `terraform-aws-n8n` uses.
- `scripts/check-example-parity.sh` (`task example-parity`, local-only):
  diffs the seven homelab examples' declared variable names against
  `examples/homelab` and fails on any undeclared difference, and checks
  that every example declaring `shared_storage_class` documents it with a
  "Shared storage across the pods" README section. Added the missing
  section to `examples/homelab-pgbouncer`, `examples/homelab-ai-assistant`
  and `examples/homelab-cloudflare-split-ingress`, which had the variable
  but no prose explaining it.
- `n8n_extra_ca_pem`, ported from the AWS sibling
  (n8n-io/terraform-aws-n8n#202). PEM-encoded CA certificate(s) the main,
  worker and webhook-processor pods trust for outbound TLS, for a
  TLS-inspecting egress proxy or a private CA. The module stores the PEM in a
  module-managed Secret, mounts it read-only at
  `/etc/n8n-certs/ca-bundle.crt`, and sets `NODE_EXTRA_CA_CERTS`. A private
  key block is rejected at plan time, as is a value with no well-formed PEM
  certificate. Changing the PEM rolls every n8n pod through a
  `checksum/extra-ca` pod annotation. The task runner sidecar is a separate
  container and does not inherit the trust. While set, the volume name
  `"ca-bundle"`, the mount path `/etc/n8n-certs/ca-bundle.crt`, and the env
  name `NODE_EXTRA_CA_CERTS` are reserved against `n8n_extra_volumes`,
  `n8n_extra_volume_mounts`, `n8n_extra_env` and `n8n_extra_env_from_secret`.
  See [`docs/tls-proxy.md`](./docs/tls-proxy.md).
- `db_postgresdb_ssl_reject_unauthorized` and `db_postgresdb_ssl_ca_pem`:
  server-certificate verification for the Postgres TLS connection, on both
  the CNPG and external paths. Defaults preserve existing behavior exactly
  (`db_postgresdb_ssl_reject_unauthorized` defaults to `false`, the value
  this module always hardcoded before). The CA is delivered through the
  chart's `database.ssl.ca` value, the one case this module uses that key;
  `config.extraEnv` still owns `DB_POSTGRESDB_SSL_ENABLED` /
  `DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED` on every other path, and a
  chart-version check (the pinned `n8n_chart_version` alone, 1.15.0 or later,
  prereleases excluded, whichever repository serves it) keeps the two from
  ever duplicating a name once a CA is active; a mirror must therefore serve
  the pinned chart unmodified. Two new `check` blocks warn, non-blocking,
  when a CA is set without verification on, or when
  `NODE_TLS_REJECT_UNAUTHORIZED=0` in `n8n_extra_env` would silently defeat
  verification with no CA supplied.
  See [`docs/postgresql-tls.md`](./docs/postgresql-tls.md) (new this
  release) for the CNPG path's per-cluster CA and how to extract it.
- `n8n_node_max_old_space_size_mb`: V8 old-space heap ceiling in MB, emitted
  as `NODE_OPTIONS=--max-old-space-size=<value>` in `config.extraEnv` on
  every n8n container. Null (the default) emits nothing and leaves V8 to size
  the heap itself. `NODE_OPTIONS` is reserved in `n8n_extra_env` only while
  this input is set, so a caller's own unrelated `NODE_OPTIONS` flags stay
  settable with it left null. Ported from this module's AWS sibling.
- `n8n_credentials_overwrite_secret_ref`: mounts one key of an existing,
  caller-managed Kubernetes Secret read-only at
  `/etc/n8n/credentials-overwrite/<key>` on the main, worker and
  webhook-processor pods, and sets `CREDENTIALS_OVERWRITE_DATA_FILE` to that
  path. The module never reads the Secret's contents, so the credential
  overwrite JSON never enters this module's Helm values or Terraform state.
  Reserves the `credentials-overwrite` volume name and
  `/etc/n8n/credentials-overwrite` mount path, and rejects
  `CREDENTIALS_OVERWRITE_DATA`/`CREDENTIALS_OVERWRITE_DATA_FILE` in
  `n8n_extra_env`, while set. Ported from this module's AWS sibling.
- `n8n_dns_config`: pod-level `dnsConfig` (nameservers, search domains,
  `ndots`) applied to the main, worker and webhook-processor pods via the
  chart's top-level `dnsConfig` value. Null (the default) omits the block
  entirely. Chiefly useful for `ndots: 1`, which stops an in-cluster or
  external hostname with fewer than 5 dots from being tried against every
  cluster search domain before being tried as written. Ported from this
  module's AWS sibling.
- `n8n_queue_worker_lock_duration`, `n8n_queue_worker_lock_renew_time` and
  `n8n_queue_worker_stalled_interval`: expose the chart's `redis.worker.lockDuration`,
  `redis.worker.lockRenewTime` and `redis.worker.stalledInterval`
  (`QUEUE_WORKER_LOCK_DURATION`, `QUEUE_WORKER_LOCK_RENEW_TIME` and
  `QUEUE_WORKER_STALLED_INTERVAL` on the pods). All default to `null`, which
  omits the key entirely and leaves the chart's own defaults (60000 / 10000 /
  30000 ms), so this is additive. Ported from terraform-aws-n8n 0.4.0.
  `QUEUE_WORKER_MAX_STALLED_COUNT` is deliberately not exposed: n8n v2 removed
  the environment variable and hardcodes Bull's `maxStalledCount` to 0.
- `n8n_executions_data_save_on_success`, `n8n_executions_data_save_on_error`,
  `n8n_executions_data_save_on_progress` and
  `n8n_executions_data_save_manual_executions`: expose the chart's
  `executions.data.saveOnSuccess` / `saveOnError` / `saveOnProgress` /
  `saveManualExecutions`. All default to n8n's own defaults (`"all"` / `"all"`
  / `false` / `true`), matching what the chart already rendered unconditionally,
  so this is additive: no existing deployment's rendered values change. Ported
  from terraform-aws-n8n 0.4.0. All four names are reserved in
  `local.n8n_managed_env_names`: the chart renders them unconditionally from
  this values path, and a caller also setting one through `n8n_extra_env` would
  duplicate the name in a container's env list, which Kubernetes resolves
  last-wins and which fails the next helm upgrade's strategic merge patch.
- `db_postgresdb_connection_timeout_ms`, `db_ping_timeout_ms` and
  `db_ping_interval_seconds`: expose `DB_POSTGRESDB_CONNECTION_TIMEOUT`,
  `DB_PING_TIMEOUT_MS` and `DB_PING_INTERVAL_SECONDS`. All default to `null`,
  which omits the variable and leaves n8n's own defaults (20000ms / 5000ms /
  2s), so this is additive. Ported from terraform-aws-n8n 0.4.0. Previously
  unsettable by any means: the chart has no values path for them, and `DB_` is
  a module-managed prefix, so `n8n_extra_env` already rejected them at plan
  time with no replacement.
- `postgres_connection_budget_check_enabled`: an opt-in (default `false`)
  advisory `check.postgres_pool_size_fits_known_max_connections`
  (`postgres_cnpg.tf`), comparing `db_postgresdb_pool_size` times the modeled
  main/worker/webhook-processor replica ceiling against `max_connections`.
  Adapted from terraform-google-n8n's
  `postgres_pool_size_fits_known_max_connections` for CNPG: on the `cnpg`
  backend the known value is `cnpg_max_connections`, since the module always
  sets it on the CNPG Cluster's `postgresql.parameters`; on the `external`
  backend, where the module manages nothing on the server, it falls back to
  PostgreSQL's own stock default of 100. Silent behind `cnpg_pooler_enabled`,
  where pod count stops being a term in the connection budget. Advisory only:
  it never fails a plan.

- `n8n_smtp`: SMTP server n8n sends user-management email through (invites,
  password resets, workflow-shared notifications). Null (the default)
  configures no mail, which is n8n's own behavior with no SMTP host set.
  Renders `N8N_EMAIL_MODE=smtp` plus the `N8N_SMTP_*` family on every pod
  type; `port` defaults to `465` and `ssl` to `true` (implicit TLS), `user`
  is optional for unauthenticated relays. The password never passes through
  this input: `password_secret_ref` names an existing Secret and key (key
  defaults to `"password"`) read as a `secretKeyRef`, so it never lands in
  Terraform state or the Helm release values. `N8N_EMAIL_MODE` and the full
  `N8N_SMTP_*` family are reserved against `n8n_extra_env`.
- `n8n_diagnostics_enabled`: the telemetry off switch. Maps to
  `N8N_DIAGNOSTICS_ENABLED`. Null (the default) omits the env var, so n8n's
  own default (`true`, phones home to telemetry.n8n.io and PostHog) stands
  untouched; set `false` to turn it off. Reserved against `n8n_extra_env`
  regardless of whether it is set.

- `examples/homelab-godaddy` documents what a trusted certificate needs.
  cert-manager has no GoDaddy DNS-01 solver, so an issuer scoped to another
  zone leaves the Order pending. The README now lists the three ways out
  (HTTP-01 on a publicly reachable address, a GoDaddy webhook solver, or
  CNAME delegation of `_acme-challenge` to a zone cert-manager can solve) and
  carries the CNAME-delegation recipe, validated live against a GoDaddy
  domain with a real Let's Encrypt certificate.
- `otel_endpoint` in `examples/homelab`, `examples/homelab-cloudflare`,
  `examples/homelab-godaddy` and `examples/homelab-pgbouncer`: the four
  examples switched OTel tracing on unconditionally and aimed it at a
  hardcoded collector address, with no variable to point elsewhere and no
  way to turn it off short of editing `main.tf`. `otel_endpoint` defaults
  to that same address, so no existing caller's rendered configuration
  changes; set it to a different collector or to `null` to disable tracing
  instead. `n8n_otel_enabled`, the exporter service name, sample rate and
  `production_only` all key off whether it is set.

- `valkey_append_only_enabled`: turns on Valkey's append-only file so the
  Bull queue survives a crash. The chart's generated config carries no
  persistence directives at all, so the server ran on its built-in
  defaults, RDB snapshots only, taken as rarely as once an hour under light
  write load; a crash or OOM kill between snapshots silently lost every job
  accepted since the last one, from both ends: the webhook had already
  answered 200 and no worker would ever see the job. Default `false`: this
  module ships the tradeoff off rather than on, since the write
  amplification it costs has no pre-existing promise to keep, unlike a
  module that already documented always-on durability. Set it `true` for
  any deployment where losing an hour of accepted jobs is not acceptable.

- `valkey_password_rotation_roll_enabled`: opt-in `checksum/valkey-password`
  pod annotation on both the n8n and Valkey releases, so a password rotation
  rolls both sides in one apply instead of leaving every pod on the old
  credential until an unrelated restart. See the entry under `### Fixed` for
  why this ships off by default rather than unconditionally.

- A `kubernetes_job_v1.cnpg_ready` readiness barrier, unconditional whenever
  `postgres_backend = "cnpg"`. `kubectl_manifest.cnpg_cluster` applies the
  Cluster custom resource and returns without waiting for it: the
  gavinbunney/kubectl provider's `wait_for_rollout` speaks Deployment,
  StatefulSet and DaemonSet, and a CNPG Cluster is none of those. On a
  brand-new install this raced n8n's own pods against `initdb`, which
  usually self-heals through a CrashLoopBackOff or two but, on a slow
  cluster, can instead expire the Helm release's own wait and roll the whole
  atomic install back with a timeout that never mentions the database. The
  new Job polls the Cluster's `rw` Service with `pg_isready`, reusing the
  same operand image the Cluster runs so no new image needs pulling, and the
  `helm_release.n8n` resource now depends on the Job instead of the Cluster
  manifest directly. Carries no `ttl_seconds_after_finished`: the TTL
  controller deletes the Job object itself, not just its completed pod,
  which previously manufactured a permanent `1 to add` on every plan past
  the TTL window. **On an existing CNPG-backed deployment's first apply
  after taking this change: one new Job object to add, nothing else
  touched.** Where CNPG is already up, `pg_isready` succeeds on its first
  attempt and the Job completes in seconds; no existing resource is
  modified and no pod is restarted.

- `cnpg_cpu_request`/`cnpg_cpu_limit`/`cnpg_memory_request`/`cnpg_memory_limit`,
  the equivalent `cnpg_pooler_*` quartet, and `valkey_cpu_request`/
  `valkey_cpu_limit`/`valkey_memory_request`/`valkey_memory_limit`: size the
  CNPG Cluster, the PgBouncer Pooler (while enabled) and the Valkey release.
  All twelve default `null`, which renders no `resources` key at all, the
  BestEffort scheduling this module has always produced; a caller who sets
  nothing sees no change to any rendered manifest. Counted into `scaling.tf`'s
  peak-CPU demand model (`cnpg_instances` × the Postgres request, the current
  `cnpg_pooler_instances` × the pooler request while the pooler is enabled,
  one Valkey term while the backend is valkey) only while the corresponding
  input is actually set, so an unsized backend contributes nothing to the
  capacity warning either, matching the rendered reality rather than assuming
  a size nobody asked for.

- `k8s_namespace_labels` / `k8s_namespace_annotations` (both `map(string)`,
  default `{}`): stamped on the namespace the module creates, caller labels
  merged last so they win. The main use is Pod Security Admission: the
  `pod-security.kubernetes.io/enforce` label has to sit on the namespace, an
  object the caller could not otherwise reach on the path where this module
  creates it, so the only previous route to a PSS-enforced deployment was
  `create_namespace = false` and owning the namespace outside the module.
  Annotations are a separate input because Kubernetes reads the two
  differently: admission and label selectors read labels, while quota and
  GitOps tooling usually read annotations. At the defaults the namespace
  renders exactly as it did before: one label
  (`app.kubernetes.io/managed-by`) and no annotations.

- `n8n_extra_env` and `n8n_extra_env_from_secret` now carve a fixed list of
  official n8n environment names out of the `DB_` / `QUEUE_` prefix guard
  (`local.n8n_env_carveouts` in `locals.tf`), checked before the prefix rule
  so these exact names pass while everything else under the prefixes stays
  blocked. The guard protected module-written connection settings but also
  caught names n8n reads directly and this module writes nowhere: the
  external-Postgres mutual-TLS client certificate and key
  (`DB_POSTGRESDB_SSL_CERT` / `DB_POSTGRESDB_SSL_KEY`, which n8n's own
  `PostgresSSLConfig` reads with no chart value and no typed input here),
  Postgres client tuning and health-check recovery tuning, query logging,
  the shared-database table prefix, and the Redis client TLS/keep-alive
  names the chart has no values path for. Every name was read directly out
  of n8n 2.44.5's own config source rather than assumed. Deliberately
  excluded: `DB_POSTGRESDB_SSL_CA`, `DB_POSTGRESDB_CONNECTION_TIMEOUT`,
  `DB_PING_TIMEOUT_MS` and `DB_PING_INTERVAL_SECONDS` already have a typed
  input each (`db_postgresdb_ssl_ca_pem` and friends); carving them out too
  would open a second door to the same destination.

- Two advisory `check` blocks (warnings only, never failing a plan):
  `check.cnpg_has_no_backup_configured` fires when `postgres_backend =
  "cnpg"` and neither `cnpg_backup` nor `cnpg_plugins` is set, since the
  deployment's only copy of every workflow, credential and execution is then
  one PVC; silenced by configuring either backup input, or by the new
  `cnpg_backup_acknowledged` input (default `null`, read by nothing, exists
  only so the check can see that the trade was deliberate).
  `check.lan_expose_ip_is_allocator_specific` fires when `metrics_lan_expose.ip`
  or `cnpg_lan_expose.ip` is set with no `annotations` alongside it: that
  field renders exactly one annotation, for whichever LB-IPAM allocator it
  was written against, and every other allocator ignores that key and hands
  out an arbitrary address with nothing reporting the drop. All seven
  examples now set `cnpg_backup_acknowledged = false` with a comment
  explaining why, since a homelab deployment's only copy of the database
  being its PVC is the documented shape there.
- `n8n_redis_timeout_threshold`'s description and a new
  `docs/troubleshooting.md` entry now document a measured failure mode
  specific to this module's default backend: a single-replica Valkey
  (`redis_backend = "valkey"`) has no standby, so at the default (`null`,
  effectively 10 seconds) every n8n pod crashes on Redis loss about 11
  seconds into any Valkey interruption. A live test that deleted the
  Valkey pod measured 31 seconds for it to come back, giving about 45
  seconds of webhook failures before self-recovery. Setting this input to
  `60000` rides out an outage of that length. Documentation only; the
  default stays `null`.
- `cnpg_ready_timeout` (number, seconds, default `600`): seconds the
  readiness barrier (`kubernetes_job_v1.cnpg_ready`) polls the CNPG
  Cluster's `rw` Service with `pg_isready` before failing. The Job's poll
  loop, added earlier in this same Unreleased section, was 300 attempts x a
  2-second sleep; the default of `600`
  reproduces that exact budget, so a deployment that leaves it unset renders
  and behaves unchanged. Independent of `n8n_helm_timeout`: this Job
  completes, one way or the other, before `helm_release.n8n`'s own wait even
  starts, so raising `n8n_helm_timeout` alone could not give a healthy but
  slow bootstrap (large WAL replay, cold storage, a busy cluster) more time
  here. The Job's own Terraform `timeouts.create` now derives from this
  input (`cnpg_ready_timeout + 300s`) instead of a separate hardcoded `15m`,
  so the two budgets cannot drift apart again.

### Changed

- `examples/homelab-cloudflare` and `examples/homelab-cloudflare-split-ingress`
  now require the Cloudflare provider `~> 5.0`, replacing the
  `>= 4.0, < 4.52.7` cap. The cap existed because 4.52.7 was believed to break
  `api_token` sourced from a sensitive Terraform variable, the exact shape
  both examples use; live-tested against a real zone on 2026-10-21, that
  belief did not hold; 4.52.7 through the newest 4.x release all configure
  and apply correctly. Both examples' `cloudflare_record.n8n` is renamed to
  `cloudflare_dns_record.n8n` (the v5 rewrite's resource rename) with a
  `moved` block, so an existing deployment's next `terraform init -upgrade`
  and `apply` carries the record's state across with no destroy/recreate:
  live-verified for both the single-record (`count`) and two-record
  (`for_each`) shape, on Terraform 1.11.4, a newer 1.x Terraform, and
  OpenTofu. The record's `ttl` is now set explicitly to `1` (automatic):
  required in v5, where v4 left it computed.

- **`n8n_execution_concurrency_limit` default `100` -> `-1`.** Breaking
  behavior change. n8n 2.44.5's `worker.ts` reads
  `N8N_CONCURRENCY_PRODUCTION_LIMIT` before the worker's own `--concurrency`
  flag and only falls back to the flag when that env var is `-1`; with the
  old default of `100`, every worker independently ran at its own
  concurrency ceiling of 100 regardless of `n8n_worker_concurrency` (default
  `10`), with no coordination between workers. A high per-worker ceiling let
  whichever worker was already running absorb a burst well before queue
  depth ever crossed the threshold that would make KEDA add useful capacity.
  Confirmed live: a 40-job burst ran entirely on one worker under the old
  default with added replicas receiving zero jobs; with
  `n8n_execution_concurrency_limit = -1` a 1000-job burst spread evenly
  across 6 workers. **Effect on an existing deployment:** on the next
  `apply`, effective per-worker concurrency drops from 100 to
  `n8n_worker_concurrency` (default `10`), and every worker pod rolls once as
  its env changes. Size `n8n_worker_concurrency` and
  `n8n_worker_keda_min_replicas` / `_max_replicas` for the new effective
  ceiling (`replicas x n8n_worker_concurrency`) before applying. Set
  `n8n_execution_concurrency_limit = 100` to keep the previous behavior.
  `n8n_worker_concurrency`'s description now states the same dependency.
  See [`docs/operations.md`](./docs/operations.md#worker-autoscaling) and
  [`docs/upgrading-n8n.md`](./docs/upgrading-n8n.md).

- `n8n_domain` / `n8n_additional_domains`: tightened the fully-qualified
  hostname validation to a per-label grammar (no label may start or end with
  a hyphen, no empty label, so a doubled dot is also rejected) plus explicit
  253-character/63-character-per-label length limits, matching this module's
  AWS sibling. The previous single-character-class regex accepted malformed
  names such as `a--b..com`.

- `n8n_image_tag` default `2.36.2` -> `2.44.5`, the latest stable n8n release
  (2.45.0 is a prerelease and is not used). **This upgrades n8n on the next
  apply and runs database migrations**: back up the database first and read
  `docs/upgrading-n8n.md`. The `n8nio/n8n` and `n8nio/runners` `2.44.5` tags
  are both published.
- `valkey_chart_version` default `0.11.0` -> `0.12.0` (Valkey 9.1.1 -> 9.1.2).
  The chart's `values.yaml` is identical between the two versions.

- `n8n_chart_version` default bumped `1.10.0` -> `1.17.0`
  (`oci://ghcr.io/n8n-io/n8n-helm-chart/n8n`, appVersion 2.44.5).
  `n8n_image_tag` is bumped separately to `2.44.5` (see above).
  Verified by rendering this module's own values through both chart
  versions (`tests/scripts/check-n8n-chart.sh`, new this release):
  - The worker Deployment's `spec.replicas` is now omitted once an
    autoscaler owns the count (chart >= 1.13.0,
    n8n-io/n8n-hosting#201), which this module's worker always
    satisfies. **One-time effect:** the first `helm upgrade` onto this
    chart version drops the live worker replica count to Kubernetes'
    default of 1 until the autoscaler (KEDA or the CPU HPA) restores
    the configured floor. No input change needed; see
    `docs/upgrading-n8n.md`.
  - Main pods no longer carry the task-runner sidecar; it now runs on
    worker pods only, matching this module's always-on queue mode.
  - `n8n_main_pdb_enabled = true` no longer renders a
    `PodDisruptionBudget`: chart 1.16.0 gates it on main running more
    than one replica (n8n-io/n8n-hosting#228), which this module never
    does. The now-moot `main_pdb_blocks_the_main_pod_node_drain` check
    was removed from `n8n.tf`.
  - An unset `n8n_image_tag` now resolves to the chart's own
    appVersion instead of the floating `stable` tag (chart >= 1.12.0).
  - The chart's own webhook Ingress routes `/mcp` directly as of chart
    1.16.0. The supplementary `kubernetes_ingress_v1.n8n_mcp` resource
    this module rendered to cover that gap was removed: an
    unconditionally empty `dynamic "path"` block fails the Kubernetes
    provider's Ingress schema validation, so leaving it dormant was not
    an option. **Resource deletion:** `terraform apply` after this bump
    destroys that Ingress on any deployment with `create_ingress =
    true`.
  - The chart-rendered env var `WEBHOOK_URL` was renamed to
    `N8N_WEBHOOK_URL` (n8n deprecated the old name as of n8n 2.35.0).
    This module's reserved-name list and its split-ingress `extraEnv`
    injection moved to the new name to match.
  - Worker readiness and liveness probes now check real health instead of
    only process existence. Chart 1.17.0 flips `redis.healthCheck.enabled`'s
    own default to `true` (n8n-io/n8n-hosting#233), which this module does
    not override: the worker's readiness probe moves from an always-passing
    `pgrep -f 'n8n worker'` exec check to an `httpGet` probe against
    `/healthz/readiness` (gated on the worker's own DB and Redis
    connection), the liveness probe moves to `httpGet` `/healthz`, and a new
    startup probe (up to 300s) holds off liveness while database migrations
    run. **Effect on an existing deployment:** every worker pod rolls once
    as its probes and the new `QUEUE_HEALTH_CHECK_ACTIVE` env var change;
    see `docs/upgrading-n8n.md`.

- **Provider constraints widened to the v3 line: `hashicorp/kubernetes`
  `~> 2.0` -> `~> 3.0`, `hashicorp/time` `~> 0.12` -> `~> 0.14`** (root, all
  seven examples, and `modules/cluster-capacity`; `modules/tls-letsencrypt`
  declares neither provider). Matches the `~> 3.0` / `~> 0.14` pins the AWS,
  Google and Azure siblings already carry. **BREAKING for any caller whose
  own root module pins `kubernetes` to `~> 2.0`:** `terraform init` cannot
  satisfy both constraints at once, so that caller's own provider
  requirement must move to `~> 3.0` (or an unconstrained/wider range) before
  picking up this version; see `docs/upgrading-n8n.md`. `terraform validate`
  now prints a cosmetic "Deprecated Resource" warning for
  `kubernetes_namespace.n8n` and the four unversioned `kubernetes_secret`
  resources in `n8n.tf` (`n8n`, `n8n_db`, `n8n_redis`, `n8n_ca_bundle`):
  kubernetes provider 3.x deprecates the unversioned resource types in favor
  of their `_v1` equivalents. The four Secrets are not renamed: the provider
  has no `moved` support across that rename for them
  (`hashicorp/terraform-provider-kubernetes` issue #2812), and renaming
  without one would destroy and recreate them. The namespace rename waited on
  the same support and ships in 0.4.1.
  All ten `.terraform.lock.hcl` files (root, seven examples, both
  submodules) regenerated for `linux_amd64`, `linux_arm64` and
  `darwin_arm64`.

- CI's `TF_VERSION` pin (`.github/workflows/terraform-tests.yml`) bumped
  `1.16.6` -> `1.17.0`, the current latest stable release. Read in full
  against this module: no breaking change applies (Terraform Policy going
  GA, provider-requirement variables/locals, and ephemeral-resource
  diagnostics are all features this module does not use). The full
  `terraform test` suite (root, every example, both submodules) passes
  identically on `1.17.0`, the `TF_FLOOR_VERSION` floor (`1.11.4`), and the
  previous pin (`1.16.6`). `TF_FLOOR_VERSION` is unchanged: the floor stays
  the floor.

- `CHECKOV_VERSION` (`.github/workflows/terraform-tests.yml`) bumped
  `3.3.9` -> `3.3.30`, the latest release. No new findings: the tree still
  scans 14 passed, 0 failed, 0 skipped, with and without the `tests/`
  `skip-path` exclusion, matching the baseline `.checkov.yaml` already
  documented. No `checkov:skip` annotation was needed.

### Fixed

- `n8n_chart_repository` set to an `https://` mirror now resolves correctly.
  `helm_release.n8n` built the OCI shape unconditionally regardless of
  scheme; the Helm provider resolves an `https://` repository through its
  index.yaml, which needs the repository and the bare chart name as separate
  arguments (the shape `helm_release.valkey` already used), not a single
  interpolated URL. The `oci://` branch (the default) is unchanged.
- An explicit `null` on `n8n_webhook_cpu_request` / `_cpu_limit` /
  `_memory_request` / `_memory_limit` or `n8n_reinstall_missing_packages` no
  longer aborts the plan with a template error from inside the warn-only
  `check.webhook_resources_sized_for_reinstall_missing_packages`. All five
  now carry `nullable = false`, so an explicit `null` falls back to the
  declared default instead of propagating into the module.
- `valkey_password_rotation_roll_enabled` (new, default **false**): turns on
  a `checksum/valkey-password` podAnnotation on both the n8n release and the
  Valkey release, so rotating the module-generated Valkey password rolls
  both sides in one apply. The password reaches n8n pods through a
  `secretKeyRef` resolved once at start and reaches Valkey as an ACL file
  loaded once at start, so without this a rotation updates the Secret and
  restarts nothing: every pod keeps the old credential until an unrelated
  restart lands on one side first, breaking the queue until the other side
  catches up. **Off by default, not just gated on the backend.** Introducing
  the checksum key into `podAnnotations` for the first time is itself a
  pod-template change, and with `deploymentStrategy = "Recreate"` (below)
  already in place, that first change takes Valkey fully down and back up
  once rather than overlapping, since the standalone PVC is `ReadWriteOnce`.
  A caller who has rotated nothing and asked for nothing should not eat that
  outage as a side effect of taking this module version; turn this on
  deliberately to get rotation-triggered rolls, and expect that one apply to
  interrupt the queue briefly. The external-redis path renders unchanged
  regardless of the toggle, since there is no module-generated credential to
  hash.
- `task_runners_config.tf`'s header now names the coupling between the
  mounted launcher config and the `n8nio/runners` image's own interpreter
  and entrypoint paths: the ConfigMap replaces the image's config wholesale,
  so an image release that moves those paths breaks both runners at once,
  silently. `docs/upgrading-n8n.md` gains a pre-bump step to diff the new
  image's own config against what this file renders before rolling out a
  runner-image change.

- The Valkey release no longer uses the chart's default `RollingUpdate`
  deployment strategy. In standalone mode (`replica.enabled = false`, the
  chart default and this module's only supported shape) the chart renders a
  Deployment against a `ReadWriteOnce` data PVC, so a rolling update starts
  the new pod while the old one still holds the volume: the new pod
  deadlocks on a Multi-Attach error and the rollout hangs until someone
  deletes a pod by hand. `deploymentStrategy = "Recreate"` is now rendered
  unconditionally, since `RollingUpdate` can never work against a
  single-attach volume on this chart; there is no input, because there is
  no working alternative to withhold it for. Latent until the first
  in-place Valkey values change, which `valkey_append_only_enabled` above
  is exactly such a change.
- **`n8n_timezone`, when set away from its default (`"UTC"`), now also
  drives `GENERIC_TIMEZONE`, not only `TZ`.** The chart renders `TZ` (the
  process clock, log timestamps) from `config.timezone`, but no template in
  the pinned chart renders `GENERIC_TIMEZONE`, which is the setting n8n's
  scheduler actually reads for Schedule Triggers; n8n's own default for it
  is `America/New_York`, not `UTC`. Any deployment that set `n8n_timezone`
  to a non-UTC value has therefore been firing scheduled workflows on US
  Eastern time regardless of that setting, while the log timestamps made the
  configuration look honored. **Effect on an existing deployment:** a
  deployment at the default `"UTC"` (set or unset) renders identically, no
  pod rolls. A deployment with a non-UTC `n8n_timezone` rolls once on the
  next `apply` as the new env var is added, and every Schedule Trigger
  starts firing at the time `n8n_timezone` actually names instead of US
  Eastern. If such a workflow's schedule was tuned, even unknowingly, to
  land at the right wall-clock time under the old US-Eastern behavior, that
  workflow's effective firing time moves on this upgrade; review schedules
  before applying if timing is load-bearing and `n8n_timezone` is not
  `"UTC"`.

- The `shared_storage_class` validation in all seven examples is now written
  `x == null ? true : (...)` instead of `x == null || (...)`. On Terraform
  1.11.4, the module's declared floor, the `||` form evaluates its right side
  even when `x` is null, so `length(null)` and `trimspace(null)` raised
  "argument must not be null" and every example's `terraform test` failed
  before its first run. Terraform short-circuits `&&`/`||` from 1.12 onward,
  which is why CI (which pins a newer version) never saw it. No behavior
  change on any version that worked before. Found by running the whole suite
  on 1.11.4.

- `examples/homelab-cloudflare` now exposes `proxy_hops`, defaulting to `2`,
  and passes it to `n8n_proxy_hops`. It had no such input and so inherited
  the module default of `1`, which is right behind ingress-nginx alone and one
  short behind the Cloudflare edge and `cloudflared`, the same chain
  `examples/homelab-cloudflare-split-ingress` already counts as `2`. With the
  count one too low n8n treats a proxy address as the client, which collapses
  every rate limit and IP restriction keyed on the client address onto one
  source, with no error. Found in a live test (`N8N_PROXY_HOPS=1` observed on
  all three pod types). An existing deployment of this example gets
  `N8N_PROXY_HOPS=2` on its next apply, which rolls the n8n pods once; set
  `proxy_hops = 1` to keep the old value.

- `n8n_compression_max_decompressed_size_bytes` and
  `n8n_compression_max_zip_entries` now render the environment variable
  names n8n actually reads: `N8N_COMPRESSION_NODE_MAX_DECOMPRESSED_SIZE_BYTES`
  and `N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES`. The module previously emitted
  both names without the `NODE_` infix, which n8n does not recognize, so a
  workflow unzipping an archive larger than the configured limit was never
  actually bounded, and a smaller limit intended as hardening was never
  applied. The two previously-reserved correct names were also free for a
  caller to set through `n8n_extra_env`, which would have produced a
  duplicate environment entry and failed the next `helm upgrade`, once the
  rendered names were aligned to match. Neither input's default changed
  (both remain `null`); this only affects a deployment that already sets
  one of them.

- `n8n_webhook_hpa_scale_up_stabilization_window_seconds` now governs the
  supplementary webhook HPA this module renders itself
  (`kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor`) whenever
  `k8s_keda_installed = true`. That autoscaler exists because the chart
  renders no webhook HPA of its own while KEDA is enabled, and it previously
  hardcoded `stabilization_window_seconds = 0`, so the input worked on the
  chart's own HPA path only. Following `docs/troubleshooting.md`'s own
  advice to raise this value and fix a scale-up-on-every-rollout loop had no
  effect at all on a cluster with KEDA attested. The input's default (`0`)
  is unchanged, so this only affects a deployment that already sets a
  non-zero value with KEDA attested.
- `n8n_task_runner_cpu_request`, `_cpu_limit`, `_memory_request` and
  `_memory_limit` now reach the task-runner sidecar container. The chart
  reads the sidecar's resources exclusively from `taskRunners.resources`
  (`_helpers.tpl`'s `n8n.taskRunnerContainer` helper); this module rendered
  them under `resources.taskRunner` instead, a key the top-level `resources`
  block does not define and no template reads, so every sidecar ran on the
  chart's own `100m`/`256Mi` defaults regardless of these four inputs'
  values. **Effect on an existing deployment:** on the next `apply`, the
  task-runner sidecar's actual CPU/memory requests and limits move from the
  chart's defaults to whatever these four inputs are set to (`200m`/`1`
  CPU, `512Mi`/`1Gi` at this module's own defaults), which rolls the worker
  pod (queue mode always runs the sidecar on worker, not main). No input's
  default changed; this restores the resource sizing the variables'
  descriptions have always documented.

- `n8n_domain` and `k8s_ingress_host_effective` (the local `k8s_ingress_host`
  falls back to) are now lower-cased once at their single definition, rather
  than only where `k8s_ingress_hosts` built the chart's own Ingress host
  list. A mixed-case hostname passes both inputs' FQDN validations (DNS is
  case-insensitive), but it previously reached `N8N_HOST`, the editor base
  URL, the webhook URL fallback, the `n8n_url` output and the derived TLS
  Secret name verbatim, in whatever case the caller typed, while only the
  routed Ingress host was normalized. A Kubernetes Secret name is a
  lowercase-only RFC 1123 subdomain, so a mixed-case `k8s_ingress_host`
  previously failed the apply on a generated internal name with an error
  that never mentioned casing; the URL mismatches were silent, since DNS and
  most OAuth providers tolerate case but a byte-for-byte comparison (e.g. a
  split-ingress mode decision keyed on whether two URLs are equal) does not.
  No deployment with an already-lowercase `n8n_domain`/`k8s_ingress_host`
  (the overwhelming majority, since a mixed-case `k8s_ingress_host` could not
  previously deploy at all) sees any rendered value change.

- `N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS` and
  `N8N_EXTERNAL_SECRETS_UPDATE_INTERVAL` are no longer reserved names. Both
  sat in `n8n_managed_env_names` under a comment implying the module sets
  them; neither was ever rendered anywhere, so the reservation only blocked
  a caller from setting either through `n8n_extra_env`. Both are now
  settable there.
- The KEDA worker `ScaledObject`'s Redis triggers no longer carry an
  `authenticationRef = { name = "" }` key. `passwordFromEnv` already
  resolves the queue password from the worker container directly, so there
  was no `TriggerAuthentication` object for the empty name to reference.
  KEDA has tolerated the empty value in practice; this removes a rendered
  value that named a nonexistent object before a future KEDA version
  starts validating it.
- Two `coalesce()` calls in `metrics_lan.tf` and `postgres_lan.tf` guarded
  `var.*_lan_expose.enabled` against `null`, but that attribute is declared
  `optional(bool, false)`, so Terraform substitutes the default for an
  absent or null value before `coalesce()` ever runs. Read directly now;
  no behavior change.
- `kubernetes_secret.n8n`'s `N8N_PORT` value now derives from
  `local.n8n_service_port` instead of a second, independent hardcoded
  `"5678"` literal. Renders the same value today; the two could previously
  drift independently.
- `examples/homelab-cloudflare`, `examples/homelab-cloudflare-split-ingress`
  and `examples/homelab-godaddy` now plan with no DNS credentials in the
  environment. Each example's DNS provider block was configured
  unconditionally, and a provider block cannot be made conditional, so the
  plugin initialized and rejected an empty credential on every plan, even
  on the documented no-DNS path where the zone/domain variable is left
  `null` because records are managed elsewhere: `must provide exactly one
  of "api_key", "api_token" or "api_user_service_key"`. Each provider now
  takes a placeholder credential only on that path; `dns.tf` creates no
  record without the gating variable, so the placeholder is never sent
  anywhere. The `GODADDY_API_KEY`/`GODADDY_API_SECRET` stub requirement
  for `terraform test`/`terraform plan` on the default path is gone with
  it; dropped from `Taskfile.yml`, the CI workflow, `AGENTS.md` and
  `CONTRIBUTING.md`. A real `apply` against GoDaddy still needs real
  credentials, unchanged.

- `examples/homelab-split-ingress` and
  `examples/homelab-cloudflare-split-ingress` now set their own Ingress's
  `nginx.ingress.kubernetes.io/proxy-body-size` annotation from
  `module.n8n.ingress_proxy_body_size` instead of a hardcoded `"32m"`
  literal, so the example and the module's own derivation cannot drift
  apart. The output defaults to the same `"32m"` while
  `n8n_payload_size_max` is left null, so both examples render identically
  until a caller sets that input.
- `check.cnpg_resource_request_not_above_limit` now fires only when
  `postgres_backend = "cnpg"`. The four inputs it compares
  (`cnpg_cpu_request`/`_limit`, `cnpg_memory_request`/`_limit`,
  `cnpg_pooler_cpu_request`/`_limit`, `cnpg_pooler_memory_request`/`_limit`)
  are each documented as only used on the CNPG path, but the check itself
  ran unconditionally: a caller on `postgres_backend = "external"` with one
  of these set above its own limit got an apply-time error over values that
  reach no Cluster or Pooler at all, matching the gating every other CNPG
  check in `postgres_cnpg.tf` already uses.
- `examples/homelab-godaddy`'s `godaddy-dns` provider block no longer
  substitutes a placeholder credential for a typed `godaddy_api_key` /
  `godaddy_api_secret` that is merely unset while its *other* typed
  counterpart is explicitly set. The placeholder gate previously evaluated
  each credential only against `godaddy_domain`, so a caller who set one
  typed credential explicitly and left the other to its
  `GODADDY_API_KEY`/`GODADDY_API_SECRET` environment variable got that
  variable's half silently overwritten by a placeholder on the destroy path
  (`godaddy_domain` turned `null` while a prior record is still in state),
  and GoDaddy rejected the delete with the record stranded in state. The
  gate now also requires the other typed credential to be unset, so a
  partially-typed credential pair keeps falling back to its environment
  variable on that path, same as before this bug, and placeholders apply
  only on the genuine both-unset no-DNS path they were meant for.

### Removed

- `N8N_RUNNERS_ENABLED` and the `n8n_runners_enabled` input 0.3.1 added. The
  variable is deprecated in n8n 2.x and inert: setting it logs a deprecation
  warning and nothing else. `n8n_task_runners_enabled` renders the sidecar and
  the request timeout, as it did in 0.3.0.

### Added (tooling)

- `tests/scripts/chart-values-diff.sh`: diffs the pinned and a candidate
  n8n chart version's `values.yaml`. `task chart-diff CANDIDATE=<version>`.
- `tests/scripts/check-n8n-chart.sh`: renders this module's own values
  tree through the pinned chart offline and asserts the chart-render
  behaviors above, so a future chart bump catches regressions in any of
  them before `n8n_chart_version`'s default moves. `task chart-check`.
- `tests/scripts/check-helm-chart-coverage.sh`: fails when
  `docs/helm-chart-coverage.md`'s version line goes stale, or the chart
  grows a top-level key the doc never mentions. `task chart-coverage`.
- `tests/scripts/lib/tf-defaults.sh`: shared helper the three scripts
  above use to read a variable's default out of `variables.tf`.
- `tests/scripts/check-n8n-chart.sh` gained a Postgres TLS CA scenario:
  proves against the real pinned chart that exactly one
  `DB_POSTGRESDB_SSL_ENABLED` and one `DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED`
  reach the main Deployment's env once `db_postgresdb_ssl_ca_pem` is active,
  alongside `DB_POSTGRESDB_SSL_CA` itself.

## [0.3.1], The AI Assistant example and the broker that never started

The `homelab-ai-assistant` example (n8n's AI Assistant and Agents module
wired to an in-cluster `n8n-sandbox-service`, the `runner.isolation:
privileged` path that works on Talos and other immutable-rootfs
distributions), a rewrite of `docs/ai-assistant.md`'s stale Sandbox
section, and one production fix: `n8n_task_runners_enabled` rendered the
runner sidecar without emitting `N8N_RUNNERS_ENABLED`, so the task
broker never started and Code nodes silently ran in n8n's own process.
Upgrading a deployment with task runners enabled rolls main, worker and
webhook-processor (the env list changes), and code execution moves into
the sidecar - where it was documented to be all along.

### Added

- `n8n_runners_enabled` starts n8n's task broker without the sidecar, for
  n8n's internal launcher (a child process of n8n, JavaScript only) or for
  task runners operated outside this module. Default false: the sidecar path
  does not need it, because `n8n_task_runners_enabled` implies the broker (see
  Fixed below), so on a default deployment this toggle adds nothing and stays
  off until broker-without-sidecar is a deliberate choice. Either toggle is
  the only door to the variable - the `N8N_RUNNERS_` prefix reservation on
  `n8n_extra_env` and `n8n_extra_env_from_secret` rejects
  `N8N_RUNNERS_ENABLED` at plan time, now pinned by tests for both inputs.

- `examples/homelab-ai-assistant`, the base deployment with n8n's AI Assistant
  and Agents module turned on and wired to a `n8n-sandbox-service` code
  sandbox. Documents (and tests) the n8n-side wiring only; the sandbox itself
  is a caller prerequisite, same as the ingress controller or the CNPG
  operator, because its Helm chart is not published to a chart repository yet.
  The README walks through standing it up with `runner.isolation: privileged`,
  the config verified end to end on Talos and the other immutable-rootfs
  distributions that cannot install the chart's default sysbox isolation. The
  install command pins `fullnameOverride=sandbox`: the example builds
  `N8N_SANDBOX_SERVICE_URL` as `<release>-api`, and without the override the
  chart's fullname helper concatenates release and chart name, so the Service
  renders as `sandbox-n8n-sandbox-service-api` and n8n points at a name that
  does not exist.

### Fixed

- `n8n_task_runners_enabled` now emits `N8N_RUNNERS_ENABLED=true` into
  `config.extraEnv`. The chart's `taskRunners.enabled` renders the
  `n8nio/runners` sidecar, its auth-token Secret, `N8N_RUNNERS_MODE` and the
  broker listen address, but no template in 1.10.0 or 1.11.0 emits
  `N8N_RUNNERS_ENABLED`, and n8n's own default is false. The broker therefore
  never listened on 5679, the sidecar sat on "Waiting for task broker to be
  ready..." with zero registrations, and Code nodes ran inside n8n's own
  process. Observed live: executions succeed, the pod is 2/2 Ready, and the
  isolation the sidecar exists for is silently absent. The sidecar toggle now
  implies the broker (an OR with `n8n_runners_enabled`, not a second knob to
  forget), a test pins the emission, and the existing disabled-path test
  proves both toggles off emits nothing.

### Changed

- `docs/ai-assistant.md`'s Sandbox section replaced: it previously pointed
  Talos readers at a hand-rolled Docker-in-Docker translation of the sandbox's
  `compose.yaml` topology. That path is superseded by `n8n-sandbox-service`
  chart 0.4.0's own `runner.isolation: privileged`, upstream as of
  [n8n-io/n8n-sandbox-service#126](https://github.com/n8n-io/n8n-sandbox-service/pull/126)
  and verified working on the same cluster the hand-rolled version was.

## [0.3.0], The single-main rollout and the backup story

Single-main rollouts made real (`n8n_main_strategy`, Recreate by default),
node drains unblocked (both PodDisruptionBudgets off where they could only
refuse), a backup story for CNPG (`cnpg_backup`, `cnpg_plugins`,
PostgreSQL 18), the chart's NetworkPolicy as a typed input, and a fix sweep
(#35-#53) for inputs that never reached the chart. Minor rather than patch,
because the defaults moved: the n8n image tag is now pinned, the main rolls
by Recreate, and a fresh CNPG cluster runs PostgreSQL 18, each a change an
existing deployment must read about before taking. Every headline claim in
this release has since been validated live against a real cluster; the
comments and descriptions cite what was observed.

### Added

- `cnpg_plugins` writes the CloudNativePG Cluster's `spec.plugins`, the CNPG-I
  declaration list the Barman Cloud Plugin is configured through. Null by
  default. A verbatim passthrough for the same reason `cnpg_backup` is one:
  this is the surface CNPG's backup story is actively moving onto, and a typed
  input would freeze one snapshot of it. The plugin's own installation and its
  `ObjectStore` resource stay with the caller; `docs/operations.md` has the
  worked example of both. Needs CloudNativePG 1.26 or newer for the Barman
  Cloud Plugin; an operator too old to know `spec.plugins` prunes the field
  silently, the same failure shape `cnpg_pdb_enabled` documents.
  `check.cnpg_plugins_need_the_cnpg_backend` warns when it is set on the
  external path, where nothing renders a Cluster to carry it.

- `check.cnpg_backup_needs_barman_in_the_image` warns when a `cnpg_backup`
  carrying `barmanObjectStore` is paired with a `minimal` or `standard` image.
  That path archives WAL by running barman-cloud binaries inside the operand
  image, and upstream ships those only in the deprecated bare-tag `system`
  images, so on any qualified tag, the new default included, archiving fails
  on every attempt and reports it only in the Cluster's status conditions.
  The tag string is the one plan-time signal there is. A backup stanza
  carrying only volumeSnapshot settings runs no barman-cloud and draws no
  warning on any image.

- `check.cnpg_backup_and_a_wal_archiving_plugin_conflict` warns when
  `cnpg_backup` carries `barmanObjectStore` while a `cnpg_plugins` entry
  declares `isWALArchiver = true`: both claim the WAL archive command, and
  which one the operator ends up running is not a choice the caller gets to
  make.

- `check.an_ingress_in_front_means_at_least_one_proxy_hop` warns when
  `n8n_proxy_hops = 0` while an Ingress is being rendered. Zero is a valid
  answer only when nothing proxies to the pods; behind an Ingress the
  connecting address is always the controller's, so trusting no
  `X-Forwarded-For` entry makes every request look like it came from one host
  and quietly defeats IP allowlists and anything else keyed on the client
  address, invisibly, since n8n logs no per-request source IP.

  The check reads whether an Ingress is really rendered rather than
  `create_ingress` alone, because `n8n_extra_helm_values` is merged last and
  can add the Ingress the module did not create or remove the one it did. An
  explicit null there is a deletion, which leaves chart 1.10.0's own
  `ingress.enabled` of false, so a deleted key means no Ingress just as an
  explicit false does.

- `n8n_main_strategy` sets the main Deployment's rollout strategy, and
  **defaults to `Recreate`, which changes how the main Deployment rolls.** The
  worker and webhook-processor Deployments are untouched and keep rolling as
  they did; they are horizontally scaled and have no single-instance
  constraint to protect.

  The chart ships `strategy: {}` behind a `with`, so it rendered nothing and
  the Deployment took Kubernetes' own default: RollingUpdate at maxSurge 25%.
  Twenty-five percent of one replica rounds up to one, so on every single
  rollout the new main went Ready while the old one was still serving, and the
  old one then had its preStop sleep plus its graceful shutdown budget to exit.

  For that window, two n8n mains shared one Redis and one Postgres. Leader
  election among mains is the licensed multi-main feature this module
  deliberately does not carry, so both pods held the schedule triggers and both
  registered on the pub/sub command channel: cron workflows fired twice, and
  nothing recorded that a second main had ever existed. On a version bump the
  incoming main also ran its one-way startup migrations while the outgoing one
  was still querying the old schema.

  Everything else the module does to guarantee a single main
  (`replicaCount = 1`, `hpa.main.enabled = false`) held except during the
  rollout that changed it. `RollingUpdate` is also accepted and is rendered
  with `maxSurge = 0`, because RollingUpdate without that key is the surging
  default under a different name.

  The visible cost: the editor and the schedulers are down for the length of a
  main restart on every apply that changes the main pod, where previously they
  appeared not to be. They were not really up, they were doubled.

- `cnpg_pdb_enabled` controls the CloudNativePG Cluster's `spec.enablePDB`, and
  **defaults to off for a single-instance cluster**, which is this module's
  default.

  CloudNativePG creates its own PodDisruptionBudget over the Postgres primary
  unless told not to. At `cnpg_instances = 1` that object is `minAvailable: 1`
  over a single pod, so allowed disruptions is 0 and the node hosting Postgres
  can never be drained, exactly the failure `n8n_main_pdb_enabled` addresses
  one layer up. Disabling the chart's PDB and leaving this one still leaves a
  node that a Talos upgrade stalls on.

  Found by deploying to a real cluster, not by reading values: the object is
  created by the operator in response to the Cluster CR, so nothing in the
  module's rendered output mentions it.

  Needs CloudNativePG 1.23 or later, where `spec.enablePDB` was added. Older
  operators prune it as an unknown field and keep creating the budget, with
  nothing reporting that the setting went nowhere.

  The default follows the instance count rather than being a flat false,
  because the two cases differ. With replicas the budget does what a budget is
  for, stopping a second Postgres node from being drained while the first is
  still catching up, and CNPG still permits evicting replicas. With one
  instance there is no second copy to protect, so it can only withhold
  availability, never preserve it.

  `check.cnpg_pdb_blocks_the_postgres_node_drain` warns when the input is
  forced true at a single instance, matching
  `check.main_pdb_blocks_the_main_pod_node_drain` one layer up.

- `n8n_main_pdb_enabled` governs whether the chart renders its
  PodDisruptionBudget over the main pod, and **defaults to false, which
  overrides the chart's own default of true.**

  The chart's PDB is `minAvailable: 1` and covers the main Deployment only,
  which this module pins to `replicaCount = 1`. That combination is allowed
  disruptions of zero for the life of the deployment: `kubectl drain` on
  whichever node holds the main pod never completes, and a Talos node upgrade
  of that node stalls in drain rather than failing, so it reads as a hung
  upgrade rather than as a policy decision anyone made. Nothing in the module
  rendered this object; it arrived as a chart default and had never been
  overridden.

  A PDB exists to keep N replicas up while a node is taken away. With one
  replica there is no N to keep, so it cannot protect anything and can only
  refuse. The main restarting briefly during a drain is the accepted cost of
  single-main Community mode. A `check` block warns at plan time for anyone
  who sets it back to true.

- `n8n_network_policy_enabled` renders the chart's `NetworkPolicy` over the n8n
  pods. Off by default, matching the chart, and exposed rather than decided
  here because what it costs depends on what a caller's workflows call.

  The module previously offered no lever at all. n8n makes arbitrary outbound
  HTTP by design, so a workflow or an SSRF-prone node can reach whatever the
  pod network can, which on a Talos cluster includes the Talos API on port
  50000.

  `docs/operations.md` documents what the chart's policy is and is not: every
  egress rule targets all destinations and differs only by port, so it is a
  port allowlist (DNS, the database port, the Redis port, 443) rather than
  segmentation. Every port in that list stays open to every destination, which
  includes anything on 443 and any host answering on the configured database or
  Redis port. It is also not something to layer under a destination-scoped
  policy of your own: Kubernetes unions the policies selecting a pod and none
  of them can subtract, so a tighter rule cannot take back a port this one has
  opened. The docs list what turning it on breaks, chiefly workflows calling
  plaintext `http://` endpoints.

  A `check` block warns when the policy is rendered alongside an OTLP collector
  the policy would cut off, because n8n does not error on a failed span export:
  the traces simply stop. It compares the endpoint's effective port against the
  allowlist as configured rather than against 443 alone, so a collector on the
  database or Redis port, an explicit loopback sidecar address, and an
  `https://` URL with a bracketed IPv6 host all pass without a warning.

- `cnpg_backup` writes the CloudNativePG Cluster's `spec.backup`, turning on
  continuous WAL archiving to an object store. Null by default, which is what
  the Cluster has always been: a database whose only copy is its PVC.

  Passed through verbatim rather than typed, which is a deliberate exception to
  how every other input here works: the field's own shape has changed under
  CloudNativePG and a typed surface would have frozen one version of it.

  It reaches the in-tree path only. CloudNativePG deprecated
  `spec.backup.barmanObjectStore` in 1.26 in favour of the Barman Cloud Plugin,
  which is configured through the Cluster's `spec.plugins` and a separate
  `ObjectStore` resource, neither of which this module renders. The in-tree
  form still works on 1.26 and later, so nothing breaks, but a cluster that has
  moved to the plugin cannot be configured through this input.
  `docs/operations.md` carries a worked example, a `ScheduledBackup` (WAL
  archiving alone is not a backup) with a note about the `method` the plugin
  path needs, and a note that restore means standing up a second Cluster.

  `check.cnpg_backup_needs_the_cnpg_backend` warns when the input is set on the
  external backend, where it reaches nothing: the destination and credentials
  Secret are written, the configuration reads as done, and no archiving
  happens.

  `prevent_destroy` was considered and is not offered: Terraform requires a
  literal in a `lifecycle` block, so it cannot be made conditional, and
  hardcoding it would make `terraform destroy` impossible for every consumer.
  The `StorageClass` reclaim policy is the lever that works, and the docs now
  say so.

- `n8n_proxy_hops` sets `N8N_PROXY_HOPS` on every pod type, replacing a
  hardcoded literal that only existed on one routing path.

  The module wrote `N8N_PROXY_HOPS = 1` when it owned the Ingress and nothing
  at all when `create_ingress = false`. A caller running their own routing is
  behind a proxy just the same, so on that path n8n trusted no
  `X-Forwarded-For` entry and attributed every request to the ingress
  controller's own address, which quietly flattens every rate limit and
  IP-based restriction keyed on the client address to a single source. Both split-ingress examples
  had worked around it by setting the name through `n8n_extra_env`, which is
  the escape hatch doing a typed input's job.

  The name is now reserved against `n8n_extra_env` and
  `n8n_extra_env_from_secret`, because the module writes it: two entries of one
  name in a container's env list is the duplicate that fails every later helm
  upgrade's strategic merge patch, rollback included.

  **Migration:** if you set `N8N_PROXY_HOPS` through `n8n_extra_env`, that is
  now rejected at plan time. Move the value to `n8n_proxy_hops`. Both
  split-ingress examples are updated. Deployments with `create_ingress = false`
  that set nothing will start sending `N8N_PROXY_HOPS = 1`, which is almost
  certainly the correction they wanted; set it explicitly if your chain is
  longer or shorter.

### Changed

- **`cnpg_postgres_image_tag` now defaults to `18-minimal-trixie`**, replacing
  the bare `16`. Two moves in one, both deliberate. The spelling moves off the
  deprecated bare rolling tags, which upstream removes when the bullseye
  images reach end of life, onto the supported `MM-TYPE-OS` form; the rolling
  behaviour within the major is unchanged. And the major moves to
  PostgreSQL 18, the major current n8n supports.

  **Existing clusters on the old default must pin before taking this module
  version.** Set `cnpg_postgres_image_tag = "16"` (or whatever you run) first,
  then plan the major upgrade as its own change. Letting the new default reach
  a running cluster is not a spelling fix: a major bump is an offline in-place
  `pg_upgrade` under current CloudNativePG, and this one also crosses from
  bullseye to trixie, which the in-place path does not support, as well as
  from the `system` image type to `minimal`, which drops the barman-cloud
  binaries the in-tree `cnpg_backup` path needs. The blue/green route (a
  second Cluster, dump/restore or logical replication) is the safe one for
  that combination; either way, take a backup first.

- `n8n_worker_keda_min_replicas` now requires at least 1. **Breaking for a
  configuration that was already producing no workers.**

  It accepted 0, documented as safe because "KEDA scales a ScaledObject to zero
  natively". KEDA does, but this input never reaches KEDA on its own: it is
  also `queueMode.workerReplicaCount`, and chart 1.10.0 gates
  `templates/deployment-worker.yaml` and `templates/scaledobject-worker.yaml`
  on the same `gt (int workerReplicaCount) 0`.

  So 0 did not park the pool at zero. It rendered no worker Deployment, no
  ScaledObject and no HPA, leaving nothing that could scale a worker back up
  when jobs arrived. The editor worked, the webhook processors answered, the
  queue filled, and no execution ever ran. Attesting KEDA did not help, since
  the ScaledObject the reasoning rested on is gated on the same number.

  True scale-to-zero would need the Deployment to exist alongside a ScaledObject
  floor of 0, which one value cannot express, so it is documented as out of
  reach rather than implied.

- `n8n_image_tag` now defaults to `"2.36.2"` instead of `null`. **This changes
  the n8n version an existing deployment runs on the next apply.**

  Null meant the chart's own default applied, which is the floating `stable`
  tag. Combined with the chart's `IfNotPresent` pull policy, that made the
  running version a property of when each node last pulled the layer rather
  than of the configuration: a main pod rescheduled onto a node with no cached
  image could land on a newer n8n than the workers beside it, run the one-way
  migrations that version brings on startup, and leave the rest of the
  deployment querying a schema it was not built for. No plan showed it,
  because nothing in the configuration had changed.

  A pinned default puts the version back in the plan, on the same policy the
  four chart version pins already follow: bumping it is a module change with
  its own entry here.

  **Before upgrading**, check what your pods are actually running
  (`kubectl exec -n <ns> <pod> -c <container> -- n8n --version`). Check a
  worker as well as a main: under the floating default they had no reason to
  agree, and if they disagree, reconcile on the higher of the two first, since
  that is the version the database schema has already been migrated to.

  Then compare that version with 2.36.2. **Behind it**, this apply is an n8n
  upgrade and runs database migrations, so read `docs/upgrading-n8n.md` and
  take a backup first. **Ahead of it**, this apply is a downgrade, and n8n's
  migrations do not run backwards: set `n8n_image_tag` to the version you are
  on before applying, because rolling an n8n version back means restoring the
  database from a backup taken before the upgrade, not changing this tag.

  To keep the old floating behaviour, set `n8n_image_tag = null` explicitly,
  which remains supported.

### Fixed

- `n8n_encryption_key_secret_ref` now reaches the chart. Setting it always
  gated the module-owned `n8n-secrets` Secret to zero, exactly as documented,
  but `secretRefs.existingSecret` stayed hardcoded to `"n8n-secrets"` instead
  of following the caller's Secret name, so the chart was pointed at a Secret
  nothing created: unless the caller's Secret happened to be named
  `n8n-secrets` itself, every pod sat in `CreateContainerConfigError`, and the
  Secret the caller actually wrote was never read. The input had no test on
  either path; three runs now cover the wiring, the default, and the
  renamed-key rejection.

- Narrowed the `gavinbunney/kubectl` constraint from `>= 1.14` to `~> 1.14` in
  every root, the only unbounded provider constraint in the repo. It applies
  every custom resource the module applies itself (the CNPG `Cluster` and
  `Pooler`, and the `ClusterIssuer` in `modules/tls-letsencrypt`), so a future
  2.0 arriving on an unrelated apply is not a risk worth carrying. The worker
  `ScaledObject` is a custom resource too, but the chart renders it, so the
  Helm release owns that one and this constraint has no bearing on it. Lock
  files refreshed.

- `cnpg_postgres_image_tag` gains a validation, which accepts the qualified
  upstream tags (`16.10-minimal-trixie` and the like) as well as the bare
  `16` and `16.10`, and rejects an empty string, a leading `v`, a tag carrying
  a registry or digest, a dot that does not sit between two alphanumerics, and
  anything past the 128 characters the reference grammar allows a tag. Before
  this validation, each of those rendered an `imageName` that failed on the
  pod, as a pull error or, past the length limit, as a reference the runtime
  cannot parse at all; they are now plan errors instead. The dot rule is narrower than the reference grammar, which
  would accept those spellings and leave them to 404; the tags upstream
  publishes are a known set, so the typo is worth catching at plan. The description now says what the default
  rolling tag actually does: a newly created instance pulls whatever minor the
  tag points at, but a running cluster does not roll, because the tag string
  does not change and CloudNativePG has no new image reference to act on. To
  take a minor deliberately, bump the tag or drive it from an ImageCatalog. Nor
  is even a recreated instance guaranteed to move: a rolling tag resolves at
  pull time and the default pull policy for a non-latest tag is IfNotPresent,
  so an instance recreated on a node that already cached this tag keeps the
  minor that node cached. It also records that the bare spellings are
  deprecated upstream in favour of the ones naming the image type and
  distribution, and that CNPG's in-place major upgrade is supported only
  between images on the same operating system distribution.

- Corrected comments and descriptions that misdescribed the code: the values
  assembly banner claimed the chart 1.11.0 schema while the pin is 1.10.0;
  `postgres_cnpg.tf` cited `existing_eks_cluster_prerequisites_confirmed`, an
  input belonging to this module's AWS sibling that has never existed here; the
  `n8n_additional_domains` ceiling was justified by an ACM quota on a platform
  with no ACM; `metrics_lan_expose` was described as exposing `/metrics`
  when a Service selects a port, so it publishes the editor and REST API on
  5678 alongside it, in `docs/operations.md` as well as in the input's own
  description; and `k8s_keda_installed` said that attesting KEDA it does not
  have leaves the `ScaledObject` unreconciled, which holds only where the CRDs
  outlived the operator - with the CRDs gone the Helm release fails on an
  unknown kind. `kubernetes_secret.n8n` now says why three of its four
  keys are not secret, and why that does not make the object safe to read.
  The "Out of scope" list in the README classified the same failure on the
  wrong axis, and named three of the six prerequisites it lists.

- Removed `random_password.task_runner_token`, which was generated once when
  the resource was first created, persisted in state from then on, and
  referenced by nothing. Its comment described it
  as the shared secret between the task broker and the runner sidecars, which
  sent anyone debugging a runner authentication problem to a value that had
  never reached a pod. The chart mints that token itself and looks up the
  existing Secret first, so it survives an upgrade rather than rotating, and
  the broker and runner are containers in the same pod and cannot skew.

- Raised the namespace delete timeout from 2 minutes to 10. Deleting a
  namespace blocks until everything inside it finalizes, and this one holds a
  CloudNativePG Cluster tearing down plus PVCs whose provisioner has to detach
  and reclaim real volumes. On a five-node Talos cluster with Longhorn that
  took several minutes, so `terraform destroy` reported "context deadline
  exceeded" for a deletion that completed on its own shortly afterwards. The
  namespace stayed in state, leaving a destroy that looked broken against a
  cluster that was already clean, recoverable only by running it again and
  watching it succeed against a namespace that no longer existed.

- `helm_release.valkey` now sets `atomic` and `cleanup_on_fail`, which
  `helm_release.n8n` has carried since a timed-out install stranded it.

  `atomic` is the one that fixes the stranding. Without it a Valkey install
  that exceeds its timeout stays in the cluster while Terraform records no
  state for it, and every later apply fails with "cannot re-use a name that is
  still in use" until someone runs `helm uninstall` by hand. The failure at
  least carries Valkey's name throughout: `helm_release.n8n` sits behind an
  explicit `depends_on` on this release, so the stranding apply reports the
  Valkey timeout itself and every later one fails on the occupied release name
  before the n8n release is attempted. What the stranding costs is that no
  apply can proceed at all until the manual uninstall.

  `cleanup_on_fail` is upgrade-only ("allow deletion of new resources created
  in this upgrade when upgrade fails"); Helm's install action has no such
  option. It does nothing for the failure above and is set so that a failed
  upgrade does not leave behind objects belonging to a revision that was then
  rolled back.

  `atomic` also changes how a failed *upgrade* behaves: it is rolled back to
  the previous revision rather than left half-applied. That is a trade rather
  than a cure. A rollback that itself fails or times out is recorded by Helm
  as a failed revision: `helm history` shows the sequence and a manual
  `helm rollback` recovers it. The stuck `pending-rollback` state, whose later
  applies fail with "another operation (install/upgrade/rollback) is in
  progress", arises only when the process is killed mid-rollback, not from
  the timeout. `helm_release.n8n` has had that exposure since it
  got the pair, so this is the same failure on a second release rather than a
  new one.

- `n8n_webhook_hpa_enabled = false` now removes the webhook processor's
  autoscaler on the KEDA path as well. The input's documented purpose is to let
  a caller attach their own policy, and off the KEDA path it worked, because
  the value feeds the chart's `hpa.webhookProcessor.enabled` and the chart
  honours it. With KEDA attested the chart ignores that value (its template is
  gated on `not keda.enabled`) and the module's supplementary HPA was gated on
  the KEDA attestation alone, so turning the input off removed nothing. A
  caller who disabled it and attached a VPA or a custom-metrics HPA got theirs
  fighting the module's over the same Deployment, which is the dual ownership
  the KEDA branch is otherwise careful to avoid.

- `n8n_prestop_sleep` now sets the drain delay it describes. It was rendered as
  an `N8N_PRESTOP_SLEEP` environment variable on every container, which nothing
  reads: chart 1.10.0 references the name in no template, and n8n declares no
  such variable (its deployment reference lists `N8N_GRACEFUL_SHUTDOWN_TIMEOUT`
  and not this one). The drain delay is a pod lifecycle hook, so the real
  window stayed on the chart's hardcoded `sleep 10` regardless of the input.

  An operator who raised it to survive a slow endpoint removal got the value
  they asked for in `kubectl describe pod` and the old behaviour in the
  cluster. It is now the chart's `lifecycle.*.preStop.command` on all three pod
  families, and the dead environment variable is no longer rendered.

- `n8n_termination_grace_period` now sets the pod's own
  `terminationGracePeriodSeconds`, not only n8n's internal shutdown budget.

  It reached `N8N_GRACEFUL_SHUTDOWN_TIMEOUT`, through the chart's
  `redis.worker.timeout`, and stopped there. The pod-level grace period, which
  is what decides when the kubelet gives up and sends SIGKILL, stayed on the
  chart's 60 whatever the input said.

  The two clocks do not start together. Kubernetes begins the grace period when
  the pod is marked for deletion, runs the preStop hook, and sends SIGTERM only
  once that hook returns, so n8n's budget starts one drain sleep late. At the
  defaults that is a 10 second sleep inside a 60 second grace period against a
  60 second budget: n8n was killed at 50 of the 60 seconds it had been told it
  had, mid-execution.

  Raising the input bought nothing and said nothing. Asking for 300 seconds of
  drain still got a pod killed at 60, so the ceiling stayed at roughly 50
  seconds of usable shutdown no matter what the input said. Executions that
  finished inside that window were fine either way; the long-running ones the
  raised budget was meant to protect were exactly the ones it did not, and a
  worker scale-down or a node drain killed them with nothing reporting why.
  The pod period is now the drain sleep plus the budget, on main, worker and
  webhook processor alike, which is what makes the variable's description true.

- `n8n_image_pull_secrets` now actually reaches the pods. It was a no-op: the
  input created a ServiceAccount, attached the registry credentials to it, and
  then no pod ever ran as it.

  The design was right and half-built. `local.n8n_manages_service_account` and
  `local.n8n_service_account_name` worked out that the module should take the
  account over and under which name, `kubernetes_service_account_v1.n8n`
  created it, and a comment explained the two-name scheme that makes enabling
  it on a live deployment safe. The rendered chart values ignored all of it and
  passed `serviceAccount.create = true, name = "n8n"` unconditionally, so the
  chart's helper went on resolving its own account.

  The symptom was a private `n8n_image_repository` failing as ImagePullBackOff
  with the credentials sitting right there, inside an atomic release that waits
  for readiness and then rolls back with nothing in the output naming the
  ServiceAccount. Nothing asserted the `serviceAccount` values, which is how it
  survived the suite.

  With the default empty pull-secret list the rendered values are byte-for-byte
  what they were, so nothing changes for deployments that do not use the input.

- `helm_release.n8n` now depends on `kubernetes_service_account_v1.n8n`. The
  ordering was described in `locals.tf` as the reason the two-name scheme
  works, and nothing enforced it: the release consumes only the account's
  name, which is a local, so no implicit edge existed. On the apply that first
  enables `n8n_image_pull_secrets` the pods could be admitted against an
  account Terraform had not created yet.

- `check.custom_image_tag_needs_a_task_runner_tag` no longer warns on a
  private mirror of the stock image. It used "the caller set a tag" as its
  proxy for "this tag may not exist upstream", which stopped being one the
  moment `n8n_image_tag` carried a default: a caller who set only
  `n8n_image_repository` inherited the module's own published-version default
  and got told to set `n8n_task_runner_image_tag` anyway. It now tests the
  tag's shape, which is what actually decides whether the chart's runner
  fallback resolves.

## [0.2.1], The pooler and the wiring audit

A PgBouncer pooler for the CNPG backend, binary data onto a shared volume, and
a bug-fix sweep (#23-#32) for inputs that were documented, validated and then
silently discarded before they reached the chart. Patch rather than minor,
deliberately: this module tracks behind its AWS sibling's versioning, and the
headline here is wiring that now does what the docs always said it did.

### Added

- `cnpg_pooler_enabled` puts a PgBouncer connection pooler in front of the
  CloudNativePG cluster and points n8n at it, with `cnpg_pooler_instances`,
  `cnpg_pooler_mode`, `cnpg_pooler_pool_size` and
  `cnpg_pooler_max_client_conn` to size it. Off by default, so nothing changes
  for existing callers.

  The problem it solves is that pod count, not CPU, is what a queue-mode
  deployment runs out of first. Every n8n pod holds `db_postgresdb_pool_size`
  persistent connections, that number is multiplied by a pod count an
  autoscaler owns, and the CNPG cluster runs `max_connections = 200`. A worker
  tier at 16 beside a webhook-processor tier at 8, at the default pool size of
  10, asks for 250 against roughly 197 usable. Past the limit pods do not slow
  down: a new worker cannot initialise its pool, exits non-zero and CrashLoops,
  and requests already in flight stall until the client gives up. In the
  default transaction mode the connection count is then
  `cnpg_pooler_pool_size x cnpg_pooler_instances` regardless of how far the
  tiers scale. Session mode is offered but does not do this: it holds a server
  connection for the life of each client session, and n8n's TypeORM pool is
  long-lived, so server connections still track pod count.

  `cnpg_pooler_enabled = true` requires `db_postgresdb_ssl_enabled = false`,
  and the module refuses the combination at plan time. The pooler serves its
  clients in plaintext and encrypts its own leg to Postgres.

- `cnpg_max_connections` sets the CNPG cluster's connection limit, default 200,
  which is what the module hardcoded before. It is also the budget
  `cnpg_pooler_pool_size x cnpg_pooler_instances` is validated against, capped
  at three quarters of it, so the pooler cannot be sized past the database it
  sits in front of and the two numbers cannot drift apart.

- `backing_services.postgres_direct_host` names the CNPG rw Service even when
  a pooler is in front, so session-scoped work that transaction pooling cannot
  carry (session advisory locks, `LISTEN`/`NOTIFY`, an interactive `psql`)
  has somewhere to go. Null on the external backend.

- `examples/homelab-pgbouncer`, the base homelab deployment with the pooler
  enabled, including measured throughput and sizing guidance: what one worker
  is worth, how to size a worker tier from a target rate, why per-node CPU and
  not the cluster total is the limit that binds, and how to measure your own
  workflow without the load generator becoming the thing you measured.

- `n8n_binary_data_mode` and `n8n_binary_data_path` move binary payloads off
  Postgres and onto a shared volume. Default `"database"`, which is what n8n
  does in queue mode and what this module has always produced, so nothing
  changes unless you opt in.

  Selecting `"filesystem"` requires a writable `n8n_extra_volume_mounts` entry
  covering the path, checked at plan time. That combination without a shared
  volume is the reason the guard exists: each pod gets its own empty directory,
  and in queue mode the pod that writes a payload is rarely the pod that reads
  it back, so the execution reports success against a reference to a file that
  is not there. Nothing errors and nothing logs.

### Changed

- **Breaking.** `N8N_DEFAULT_BINARY_DATA_MODE` and `N8N_STORAGE_PATH` are
  reserved names again, rejected from `n8n_extra_env` and
  `n8n_extra_env_from_secret` with a message naming `n8n_binary_data_mode` and
  `n8n_binary_data_path` instead.

  **Upgrade note.** If you set either name through `n8n_extra_env` or
  `n8n_extra_env_from_secret`, replace the entries with the two inputs. `n8n_extra_env = [{name =
  "N8N_DEFAULT_BINARY_DATA_MODE", value = "filesystem"}, {name =
  "N8N_STORAGE_PATH", value = "/opt/n8n-shared/storage"}]` becomes
  `n8n_binary_data_mode = "filesystem"` and `n8n_binary_data_path =
  "/opt/n8n-shared"`, with the module appending `storage/` itself. Nothing about
  the rendered environment changes, so no pod restarts on the value.

  They were briefly unreserved because before these inputs there was no other
  way to reach the setting. That left the mode with two doors and only one of
  them checked: filesystem mode set through `extraEnv` skipped the shared-mount
  validation, skipped `N8N_STORAGE_PATH`, and still reported `filesystem` while
  the pods wrote to per-pod local disk, which is the silent loss the validation
  exists to prevent.

- **Breaking.** `n8n_extra_helm_values` no longer accepts an overlay that sets
  `config.extraEnv`. Helm replaces lists rather than merging them, so such an
  overlay substituted the module's whole environment list: `N8N_ENCRYPTION_KEY`,
  every database and queue connection variable and the binary data mode
  disappeared, the release installed anyway, and the pods came up misconfigured
  with nothing reporting it. The input's description has warned about this since
  it existed; a warning in prose is not a check. Everything else the overlay
  reaches is unchanged. Use `n8n_extra_env` and `n8n_extra_env_from_secret`,
  which append to the list rather than replacing it.

### Fixed

- The `tls-letsencrypt` submodule validates its `name` input as a Kubernetes
  object name at plan time. An invalid name previously failed only mid-apply,
  and the derived `"<name>-account-key"` Secret name bypassed the shape check
  the explicit `private_key_secret_name` input already carried; the new
  validation covers both, capped so the derived name stays inside the
  253-character limit.

- A sweep of documentation and comments that contradicted the code. The most
  load-bearing: `n8n_templates_enabled` / `n8n_personalization_enabled`
  claimed that setting `true` emits no env var (both are rendered explicitly
  either way); README and ROADMAP said binary data "stays on filesystem mode"
  (the default is Postgres, `n8n_binary_data_mode`); `docs/operations.md`
  said WEBHOOK_URL travels via `config.extraEnv` (it is the chart's
  `webhook.url` except on a split ingress) and showed a capacity warning with
  a `main 3 ×` line the code cannot produce; two autoscaling descriptions
  cited AWS-sibling inputs (`node_max`, `node_instance_type`,
  `n8n_main_hpa_max_replicas`) and a README section that do not exist here;
  `docs/helm-chart-coverage.md` called `replicaCount` "exposed" (pinned, no
  input) and `taskRunners.launcher` "not exposed" (its `autoShutdownTimeout`
  is a headline 0.2.0 input); `docs/module-contract.md` counted four examples
  and 7 roots (six and 9); a comment pointed at a `refactoring.tf` that never
  existed in this repo; four comments still justified guard-style ternaries
  by a Terraform 1.9 floor (the floor is 1.11, which short-circuits - the
  style stays as a consistency rule); one comment claimed the chart has no
  `redis.tls` key (it does; the env route is kept deliberately); and the
  `n8n_domain` local's comment described lowercasing that happens elsewhere.
  The Unreleased section also carried two `### Changed` headings.

- The examples' commented AI-Assistant recipe in `homelab-cloudflare` and
  `homelab-godaddy` was two revisions stale and actively harmful: it told the
  reader to `concat()` onto an `n8n_extra_env` assignment that no longer
  exists, and to pass the secret-backed API key through
  `n8n_extra_helm_values` `config.extraEnv` - the exact overlay the module now
  rejects, because Helm replaces that list wholesale and the deployment's own
  environment silently disappears with it. Both now carry the current recipe
  (`n8n_extra_env_from_secret`), matching the other examples. Also in the
  examples: a bare `~/` kubeconfig path is rejected (it resolves to the home
  directory - the same directory-as-KUBECONFIG failure an empty path was
  already rejected for), the `kubeconfig_path` description names all three
  providers that read it, the Cloudflare record comment no longer attributes
  itself to `examples/homelab`, and four test runs that existed in some
  examples but had been dropped from their siblings (shared-storage
  binary-data wiring, DNS gating, namespace ownership) are restored so the six
  suites assert the same contracts again.

- Three classes of shell bug in `tests/scripts/smoke-test.sh`, each hiding the
  exact failure its check exists to report. Under `set -euo pipefail`, an
  unrouted webhook prefix made the ingress check's `grep` pipeline abort the
  whole script instead of printing the `fail` line, and a missing catch-all
  `/` rule did the same to its `warn`. The ScaledObject lookup read `$?` on
  the line after a plain assignment, which `set -e` never reaches, so the
  "kubectl failed" branch was unreachable. And four `curl ... || echo "000"`
  fallbacks doubled the `000` curl itself writes on a connection failure,
  producing `000000` and skipping the "connection failed" branch - the same
  bug the healthz check already documents and fixes for itself.

- The capacity diagnostic no longer counts a `NoExecute`-tainted node as
  schedulable supply. `NoExecute` blocks new scheduling the same way
  `NoSchedule` does and additionally evicts what is already running, so a node
  held by one (`node.kubernetes.io/out-of-service`, say) inflated the
  apparent capacity and could suppress the very warning the check exists to
  raise - the one direction the model documents it will not be wrong in.
  `PreferNoSchedule` nodes stay counted, since that taint is a preference
  rather than a bar. The taints read is also guarded against a provider
  returning `null` instead of an empty list, which was a hard plan error
  outside any check block.

- The module's `n8n-secrets` Secret no longer carries a `WEBHOOK_URL` key. The
  chart reads exactly four keys from it (`N8N_ENCRYPTION_KEY`, `N8N_HOST`,
  `N8N_PORT`, `N8N_PROTOCOL`); the fifth was never referenced by anything, and
  it computed the URL from `n8n_domain` alone, so whenever `k8s_ingress_host`
  named a different host the Secret showed a different WEBHOOK_URL than the
  one the pods actually run. Dead and wrong is the worst combination for a
  value people read while debugging webhook delivery. Removing it is an
  in-place Secret update; the pods' environment is untouched.

- `redis_key_prefix` now reaches all three of its consumers. The variable
  description has always said it moves n8n's key prefix
  (`N8N_REDIS_KEY_PREFIX`), Bull's (`QUEUE_BULL_PREFIX` via the chart's
  `redis.prefix`) and the KEDA `listName` together; the code only ever moved
  the KEDA half. Setting it therefore repointed the scaler at
  `<prefix>:jobs:wait` while Bull kept writing under `bull`, freezing worker
  autoscaling at its floor, and delivered none of the per-deployment isolation
  that is the input's whole purpose: two deployments sharing one Redis kept
  crossing pub/sub channels exactly as if the input did not exist. All three
  now derive from the one input, and leaving it null still renders neither env
  var so n8n's `n8n` and Bull's `bull` defaults keep applying.

- The KEDA worker trigger now consumes an external Redis endpoint the same way
  n8n does, which the variable descriptions have promised all along. Four
  defects in one trigger block: the address hardcoded `:6379`, so any other
  `redis_port` had n8n executing against one address and KEDA scaling on one
  that answers nothing; `redis_transit_encryption_enabled` never set
  `enableTLS`, so the scaler dialled a TLS listener in plaintext;
  `redis_username` never reached the trigger, so an ACL-authenticated endpoint
  had KEDA authenticating as `default`, which usually cannot `LLEN` the bull
  lists; and `passwordFromEnv` was rendered unconditionally (its gate compared
  a never-null local against null), naming an env var that does not exist on
  the no-auth path. In every case the workload ran fine while queue-depth
  autoscaling silently froze at the floor. The trigger now shares the resolved
  host/port with the workload and gates all three auth fields on the same
  conditions the chart values use.

- An external Redis without an AUTH token no longer breaks every pod.
  `redis.passwordSecret` was rendered unconditionally, and on the no-auth
  external path it named `n8n-redis-secret`, a Secret the module only creates
  when `redis_auth_token` is set (with `redis_auth_token_secret_ref` the
  reference points at the caller's own Secret instead). The chart
  then gave every main, worker and webhook-processor container a secretKeyRef
  to a Secret that does not exist, and the whole deployment sat in
  `CreateContainerConfigError`. The key is now rendered only when there is a
  credential behind it: always on the valkey path, and on the external path
  exactly when one of the two auth inputs is set.

- `n8n_execution_timeout`, `n8n_execution_timeout_max`,
  `n8n_execution_concurrency_limit` and `n8n_pruning_max_count` now actually
  reach the pods. They were rendered under `config.executions`, a key the chart
  never reads: the chart's executions settings live in a top-level `executions`
  block, and only pruning `enabled`/`maxAge` happened to also be rendered
  there. So the four inputs were accepted, validated, documented and silently
  discarded, and every deployment ran the chart's own defaults instead:
  no execution timeout (`-1`) rather than the documented 7200, a 3600
  `timeoutMax` rather than 7200, no concurrency limit rather than 100, and
  pruning maxCount 10000, which only matched the module default by
  coincidence. The values now merge into the top-level block, so deployments
  that never set these inputs will see a plan updating the release values and
  should expect the documented defaults to start applying, most visibly
  `EXECUTIONS_TIMEOUT=7200` and `N8N_CONCURRENCY_PRODUCTION_LIMIT=100`. To
  keep the previous effective behaviour, set `n8n_execution_timeout` and
  `n8n_execution_concurrency_limit` to `-1`, `n8n_execution_timeout_max` to
  `3600`, and leave `n8n_pruning_max_count` at its default (10000, which is
  also what the chart was applying). The contract
  test asserting these inputs was itself asserting the dead subtree, which is
  how this survived: it now asserts against the merged values tree and that
  `config.executions` stays unrendered.

- Five bugs in the examples, all present since they were written and all in the
  copies every example shares.

  The shared-storage claim waited to bind, which deadlocks against a
  `WaitForFirstConsumer` `StorageClass`: nothing can consume the claim until the
  Helm release exists, and the release is downstream of the claim. It ended as a
  five minute timeout blaming the claim. `wait_until_bound = false` now.

  The namespace changed owner when `shared_storage_class` went from unset to
  set, moving between the module's resource address and the example's in one
  apply. Terraform had no reason to sequence that safely, so it either failed
  `AlreadyExists` or destroyed the module-owned namespace first, taking n8n,
  CloudNativePG, Valkey and every PVC with it, with nothing in the plan reading
  as "this deletes your database". The examples own the namespace
  unconditionally now. **Every existing deployment needs one
  `terraform state mv` before the next apply.** Which one depends on the
  address that is actually in state, not on how the variable is set: run
  `terraform state list | grep kubernetes_namespace.n8n` and move whichever of
  `module.n8n.kubernetes_namespace.n8n[0]` or `kubernetes_namespace.n8n[0]`
  exists to `kubernetes_namespace.n8n`. Removing the `count` dropped the index
  on the second. Both commands are in `storage.tf`. Without the move the next
  apply plans that same destroy.

  `kubeconfig_path` accepted a trailing backslash, which escapes the closing
  quote of the generated `kubectl_config_command` and leaves the export
  unterminated. It also accepted the empty string, which resolved to the
  example directory and made the smoke test export a directory as
  `KUBECONFIG`. Both rejected now.

  A relative `kubeconfig_path` resolved against the root module for Terraform
  and against the invoking shell for `smoke-test.sh`, which the documented
  `TERRAFORM_DIR=examples/...` form runs from the repository root, so the two
  named different files. Resolved to absolute, and only when genuinely
  relative: `abspath` prepends a drive to an absolute POSIX path on Windows,
  which would make the output depend on where Terraform ran.

  Windows separators are normalised to forward slashes on the way into that
  double-quoted shell string, and only there: on POSIX a backslash is an
  ordinary filename character, so `/tmp/kube\config` used to reach the
  providers intact and the smoke test as `/tmp/kube/config`. A drive letter is
  the marker. Which also means a drive-relative path like `C:config` is
  resolved rather than passed through, having named a path against the current
  directory of drive C rather than against its root all along.

- `backing_services.binary_storage` reported the constant `"filesystem"` on
  every path, including the default one where binary data goes to Postgres. It
  now reports `n8n_binary_data_mode` directly, and an override from the two
  env inputs is impossible: both names are reserved again (see Changed above).
  Wrong since the initial release; see issue #18.

- `backing_services.postgres_host` resolves to the pooler Service when
  `cnpg_pooler_enabled` is true. It is what n8n connects to, so anything
  reading it to reach the database follows n8n. Unchanged when the pooler is
  off.

## [0.2.0], The task-runner round

Two fixes, two description corrections and one new input, all in the
task-runner and metrics surface. Both fixes are inputs that silently did
nothing, which is why this is a minor bump rather than a patch: the values you
set start taking effect.

`n8n_task_runner_auto_shutdown_timeout` reached the wrong containers, so the
runner sidecar stayed on the chart's 15 seconds whatever you asked for. Fixing
it moved the value out of `config.extraEnv` and onto
`taskRunners.launcher.autoShutdownTimeout`, and both halves of that move change
the rendered chart values. So if `n8n_task_runners_enabled` is true, this
upgrade rolls your pods whatever you set the timeout to, including leaving it
at the default: `config.extraEnv` loses an entry every n8n container carries,
which is main, worker **and** webhook-processor. Only callers with task runners
disabled plan clean. If you had set the input, the sidecar's environment also
changes and the runners start honouring the value for the first time.

`n8n_metrics_enabled` sets three environment variables and only reserved one of
them. Passing either `N8N_METRICS_INCLUDE_QUEUE_METRICS` or
`N8N_METRICS_INCLUDE_CACHE_METRICS` through `n8n_extra_env` or
`n8n_extra_env_from_secret` is now a plan-time error rather than a duplicate
env entry. That is the one upgrade that can fail: delete the entry, since the
module already sets the same value.

`n8n_task_runner_max_concurrency` is new and defaults to null, which changes
nothing until you set it.

### Added

- `n8n_task_runner_max_concurrency` input: the maximum number of tasks a single
  task-runner process will execute at once, wired to
  `N8N_RUNNERS_MAX_CONCURRENCY` through the `env-overrides` block of the
  `n8n-task-runners.json` ConfigMap. The name was already in that file's
  `allowed-env` list for both runners, so only the input was missing. The chart
  has no typed value for it and no hook for adding environment to the sidecar,
  and `config.extraEnv` would put it on containers that never read it, so the
  ConfigMap is the only correct place. Defaults to null, which omits the key and
  leaves each runner on its own default: 10 for JavaScript, 5 for Python. Those
  disagree, so no single number could be a neutral default here.

### Fixed

- `n8n_task_runner_auto_shutdown_timeout` now reaches the task-runner sidecar.
  It was rendered into `config.extraEnv`, which the chart puts on the n8n
  containers only, so the launcher never saw it and the sidecar stayed on the
  chart default of 15 no matter what the caller set. It is now set on
  `taskRunners.launcher.autoShutdownTimeout`, the key the chart renders into
  the sidecar's environment. Callers who set this input and saw no change in
  runner behaviour will see it take effect on the next apply; callers who left
  it at the default get the same 15 seconds as before.

- `N8N_METRICS_INCLUDE_QUEUE_METRICS` and `N8N_METRICS_INCLUDE_CACHE_METRICS`
  are now reserved names. `n8n_metrics_enabled` has always set them alongside
  `N8N_METRICS`, but only `N8N_METRICS` was on the reserved list, so a caller
  could also pass one of them through `n8n_extra_env` and the module rendered
  the same name twice in one container's env list. Kubernetes takes the last
  one silently, which is the override the reserved list exists to prevent.
  Setting either through `n8n_extra_env` or `n8n_extra_env_from_secret` is now
  a plan-time error. The remaining `N8N_METRICS_INCLUDE_*` groups are
  unaffected and stay callable: the module has no opinion about them.

### Changed

- `n8n_metrics_enabled`'s description now lists all three environment
  variables it sets rather than only `N8N_METRICS`, and says that the endpoint
  being on is not the same as the metrics being on, since most of n8n's
  `N8N_METRICS_INCLUDE_*` families default to false. No behaviour change.

- `n8n_task_runner_cpu_limit`'s description now says what it costs to leave at
  the default. On a Python Code-node benchmark, a single worker with KEDA
  pinned, raising the sidecar CPU limit was worth 3.8x on its own and 6.6x
  together with concurrency, which makes it the dominant of the two runner
  throughput levers. The reason is specific to Python: that runner executes
  each task in a forked child process, so it is CPU-hungry in a way a sidecar
  is not assumed to be. No default changed. Worth reading alongside the note
  that runner saturation is invisible to queue-depth autoscaling, since at low
  concurrency the Redis queue stays empty while requests still stall, and KEDA
  sees nothing to scale.

## [0.1.0], First stable release

Same module tree as `0.0.1-beta.5`. Nothing to plan on upgrade, and no input,
output or rendered value changes: this exists so that version constraints work.

Every tag before this one is a semver pre-release, and neither Terraform nor
OpenTofu matches a range constraint against a pre-release. `version = "~> 0.0"`
resolved to nothing at all rather than to `0.0.1-beta.5`, so the only usable
pin was an exact one, and consumers got no patch upgrades without editing the
version by hand. Dropping the suffix fixes that and nothing else.

Still pre-1.0. Under semver a `0.x` minor bump may break the input surface, so
`~> 0.1` is the constraint to use: it takes patches and holds the minor. `1.0.0`
is a promise to make when the variables stop moving.

### Changed

- Documentation now pins `~> 0.1` where it pinned `0.0.1-beta.5` exactly, and
  the pin-exactly rationale is replaced by the range guidance above. The git
  source form is unchanged in mechanism and moves to `?ref=0.1.0`.

## [0.0.1-beta.5]

Closes the one item `0.0.1-beta.4` shipped as known and not fixed: on a split
ingress, connecting a Slack agent returned 404 at the end of the OAuth flow.

Both split-ingress examples now route `/rest/projects` on the webhook hostname
to the main pods. No module input, output or rendered value changes, so
upgrading replans only the two example Ingress objects, and only if you deploy
from those examples. A single-hostname deployment is untouched.

### Fixed

- **Agents chat integrations 404 on a split ingress.** n8n builds the Slack
  app-install URL and the platform event callbacks by appending
  `/rest/projects/<id>/agents/...` onto `getWebhookBaseUrl()`, which is
  `WEBHOOK_URL`, which is the webhook hostname. Those are main-pod routes, and
  the webhook Ingress routed none of them, so the callback 404ed after the user
  had already granted consent, with nothing logged. Upstream n8n's
  construction, unrelated to `N8N_EDITOR_BASE_URL` and not fixable by
  configuration: verified from inside the pods that a webhook-processor serves
  no `/rest` route at all (404 on every one, against 401/200 on a main), so the
  path has to be routed. Both split-ingress examples gained the rule, each
  covered by a test that fails without it.

### Changed

- The webhook hostname in both split-ingress examples now serves
  `/rest/projects` in addition to the webhook prefixes. Scoped to that prefix
  rather than all of `/rest`, because it is the entire surface those
  constructions use: `/rest/login`, `/rest/credentials` and the rest of the
  REST API stay off that hostname. It is a literal prefix, so it needs no regex
  and no controller-specific annotation. The examples' READMEs and variable
  descriptions now describe that surface rather than claiming nothing else is
  routed there, and deleting the block restores the old surface for anyone not
  using Agents chat integrations.

## [0.0.1-beta.4]

The AI Assistant round. Adds an input for secret-backed environment variables
and an output naming the OAuth2 redirect URI, and fixes a split ingress
labelling the editor with the webhook hostname, which broke every OAuth
credential on that topology.

Upgrading from `0.0.1-beta.3` plans clean on a single hostname. On a split
ingress it replans the n8n release: `WEBHOOK_URL` and `N8N_EDITOR_BASE_URL`
move out of the chart's ConfigMap and into `config.extraEnv`, and the second of
those changes value. The pods restart. No data is touched, and every output
that already existed keeps its value on every path; `n8n_oauth_callback_url` is
new, and adding it is the only output-level change.

### Added

- `n8n_oauth_callback_url` output: the redirect URI to register with any OAuth2
  provider a credential will use. n8n builds it from `N8N_EDITOR_BASE_URL`, so
  on a split ingress it sits on the editor hostname and never the webhook one,
  which is not derivable from the other outputs and is the thing that was wrong
  in the release before this one. Re-exported by both split-ingress examples,
  which now assert it lands on `editor_host` and refuse it on `webhook_host` -
  the regression guard that could not exist while nothing exposed the value.

- `n8n_extra_env_from_secret` input: environment variables for the n8n pods
  sourced from keys of existing Kubernetes Secrets, rendered as
  `valueFrom.secretKeyRef` entries. `n8n_extra_env` is typed as name/value
  pairs, so every secret a caller needed to pass had to go through it in
  plaintext, landing in the Helm release and in Terraform state. The documented
  alternative was an `n8n_extra_helm_values` overlay, which does not work for
  this: Helm coalesces maps across values documents but replaces lists, so an
  overlay setting `config.extraEnv` substitutes its own list for the module's
  entire one, dropping `N8N_ENCRYPTION_KEY` and every connection variable. The
  release still installs and the pods come up misconfigured. The new input
  appends instead, and rejects module-managed names and names already set in
  `n8n_extra_env`.

### Fixed

- `N8N_ENDPOINT_*` is now reserved. The module hardcodes the path segments n8n
  serves and then publishes them: `n8n_webhook_path_prefixes` lists `/webhook`,
  `/webhook-waiting`, `/form`, `/form-waiting` and `/mcp`, the examples route
  exactly those five on the webhook Ingress, and `n8n_oauth_callback_url`
  spells `/rest` into the redirect URI. Each of those segments is an
  `N8N_ENDPOINT_` variable, and repointing one through `n8n_extra_env` left the
  Ingress routing the old segment and the outputs advertising it while n8n
  answered on the new one, with the module reporting both as correct.

- `examples/homelab-cloudflare-split-ingress` had no `.terraform-docs.yml`, so
  `terraform-docs --output-check` there printed its help text and exited 0. The
  example was enumerated in the Taskfile and in CI all along; the check simply
  could not fail, so that README was never actually verified against the code.

- `n8n_extra_env_from_secret` accepted Secret names the API server rejects.
  The `secret_name` check matched one `[a-z0-9.-]` character class, which
  admits `a..b` and `a-.b`, so the guard passed exactly the malformed names it
  exists to catch and the pod stuck in `CreateContainerConfigError` long after
  Helm reported success. Now matched label by label, with the 253-character
  limit.

- `N8N_EDITOR_BASE_URL` named the webhook host on a split ingress, breaking
  every OAuth2 credential. Chart 1.10.0 derives that variable from the first
  ingress host and, failing that, from `webhook.url`, on the stated assumption
  that "webhook.url is the domain". With `create_ingress = false` the chart has
  no ingress host to read, so it labelled the editor with the webhook
  hostname. Nothing warned: the editor still loaded, and webhook delivery still
  worked. What broke was every absolute URL n8n builds from
  `getInstanceBaseUrl()`, which prefers `N8N_EDITOR_BASE_URL` over
  `WEBHOOK_URL` - above all the OAuth2 redirect URI,
  `<editor base>/rest/oauth2-credential/callback`. Sent to the webhook host it
  404s twice over: a split ingress routes only the webhook prefixes there, and
  the webhook processor serves no `/rest` routes even when reached. So
  connecting any OAuth credential failed at the provider's callback while
  everything else kept working, which points the search at the wrong half.

  The module now empties the chart's `webhook.url` on that path, which
  suppresses both chart keys and their `configMapKeyRef` entries, and sets
  `WEBHOOK_URL` and `N8N_EDITOR_BASE_URL` from `config.extraEnv` instead.
  Overriding in place was not an option: a second entry of the same name in a
  container's env list fails the strategic merge patch on the next `helm
  upgrade` and leaves the release stuck in `failed`.

  Affects `homelab-split-ingress` and `homelab-cloudflare-split-ingress`.
  Single-host deployments are untouched, and the `n8n_webhook_url` output is
  unchanged on every path.

### Changed

- `n8n_extra_helm_values` description corrected. It claimed `valueFrom`-shaped
  environment entries were its most useful application, which was the one
  thing it could not safely do.

## [0.0.1-beta.3]

Adds a fifth example, an output, and an opt-in shared-storage pattern to every
example. The module's only behavioural change is the new output, so an upgrade
from `0.0.1-beta.2` plans clean unless you opt into shared storage.

### Added

- `n8n_webhook_url` output: the base URL n8n advertises in every production
  webhook, form and MCP URL it generates. The module exposed `n8n_url`, the
  editor address, and nothing carrying `WEBHOOK_URL`, so a caller running the
  split-hostname topology had no way to assert the one value that defines it.
- `examples/homelab-cloudflare-split-ingress`: the split-hostname topology
  behind a Cloudflare Tunnel. One proxied CNAME per hostname, `proxy_hops`
  defaulting to 2 for the extra edge, both DNS and storage opt-in.
- Optional shared `ReadWriteMany` storage in all five examples, off by
  default. Queue mode runs main, worker and webhook-processor pods that share
  no filesystem, and the chart's own `data` volume is an `emptyDir` on main
  only, so anything one pod writes to local disk is invisible to the other
  two. Setting `shared_storage_class` creates one claim, mounts it into all
  three, and moves binary data onto it.
- `proxy_hops` input in both split-ingress examples. `N8N_PROXY_HOPS` was
  hardcoded to `"1"`, which is right behind ingress-nginx alone and wrong
  behind anything in front of it.

### Fixed

- Examples that set `shared_storage_class` could fail their first apply with
  `namespaces "..." not found`. Handing namespace creation to the example left
  the module's Secrets, CNPG `Cluster` and Valkey release with no dependency on
  it, so Terraform was free to schedule them first. The examples now pass the
  namespace resource attribute through `k8s_namespace`.
- `kubectl_config_command` in every example read `current-context` from
  `kubeconfig_path` and then set it in the *default* kubeconfig: a no-op when
  the two matched, and a switch to the wrong cluster when they did not. It now
  exports `KUBECONFIG`, quoted, with a leading `~/` rewritten to `$HOME/`.
- The hostname validation in both split-ingress examples accepted names with an
  empty label or a label ending in a hyphen. Both reach the `Ingress` host
  field and are rejected by the API server, so the failure surfaced on apply
  rather than at plan.
- `k8s_ingress_host` was set in both split-ingress examples where it does
  nothing: every consumer of it is gated on `create_ingress`.
- The README pointed OpenTofu users at the registry address. OpenTofu resolves
  modules against a separate index this module is not published to, so the
  short form fails with `Module not found`. Usage now gives the git source.
- `editor_ingress_extra_annotations` claimed an IP allowlist is meaningful only
  on a path that reaches nginx directly. With `use-forwarded-headers` and
  `compute-full-forwarded-for` it works through a tunnel too.

### Changed

- `openspec/` and `reports/` are no longer tracked. Neither was ever published,
  and the comment claiming release tags excluded them described an exclusion
  nothing implemented.
- `AGENTS.md` states the commit-message convention, aligned with
  `CONTRIBUTING.md`.

## [0.0.1-beta.2]

Documentation only. No inputs, outputs, resources or defaults changed, so an
upgrade from `0.0.1-beta.1` plans clean.

### Fixed

- The Helm cache workaround in `docs/troubleshooting.md` told readers to add a
  chart repository that no longer exists, was never the repository this module
  pulls from, and could not have been added that way regardless: the n8n chart
  is an OCI reference, which resolves directly rather than through an
  `index.yaml`. The step is now keyed on the repository scheme, so it stays
  correct whichever way `n8n_chart_repository` and `valkey_chart_repository`
  are pointed.
- `n8n_chart_repository` suggested mirroring to "an ECR OCI repository in this
  account". There is no cloud account anywhere in this module.
- The smoke-test summary in `tests/scripts/README.md` claimed `/healthz` is
  checked over an ALB. It goes through the `Ingress`.
- The bug-report template asked reporters for a version "e.g. `0.1.0`", a tag
  that belonged to the AWS module this one was forked from and no longer
  exists.

### Changed

- The community-project warning is now the first thing in the README rather
  than half a sentence inside a paragraph about module shape. The module is
  listed on the public registry one search result away from `n8n-io/n8n/aws`,
  under a name built from the same three words, and the registry renders the
  README and nothing else. The warning names that module and points AWS users
  at it.

## [0.0.1-beta.1], First release

Initial public release of `terraform-kubernetes-n8n`: a single resource-bearing
root module that deploys [n8n](https://n8n.io) in queue mode onto a Kubernetes
cluster the caller already runs. The module's shape mirrors its
[`terraform-aws-n8n`](https://github.com/n8n-io/terraform-aws-n8n) sibling:
one root, `versions.tf`/`variables.tf`/`locals.tf`/`outputs.tf` plus one file
per concern, no nested `module` calls in the deployment path.

Where the cloud siblings provision a cluster *and* the workload, this one
cannot: "create a Kubernetes cluster" is not a resource any provider offers
generically. It owns the workload and its backing services, and treats the
cluster, ingress controller, cert-manager, CloudNativePG, KEDA, `StorageClass`
and DNS as caller prerequisites.

### Added

- **A single `terraform apply`** bringing up the namespace, Secrets,
  ServiceAccount, backing services and the n8n Helm release together: no
  separate infrastructure tier, and no cloud provider declared or required.
- **n8n in queue mode**, separate worker and webhook-processor pools, on the
  Community edition throughout, no licence is required or accepted.
- **CloudNativePG** for PostgreSQL (`postgres_backend = "cnpg"`), or an
  external endpoint. The operator generates the credentials into its own
  `<cluster>-app` Secret, so there is no password input on that path.
- **Valkey** for the Bull queue (`redis_backend = "valkey"`), or an external
  endpoint with optional TLS, auth token, username and timeout.
- **Multi-domain `Ingress`** with all five webhook path prefixes routed to the
  webhook processors, cert-manager TLS through a named `ClusterIssuer`, or
  `create_ingress = false` for caller-owned routing with the namespace, Service
  names, port and prefix list exposed as outputs.
- **Worker autoscaling on queue depth** via KEDA when `k8s_keda_installed`
  attests the operator is present, falling back to the chart's CPU HPA, plus
  main and webhook HPAs and an advisory cluster-capacity diagnostic.
- The n8n runtime, execution, lifecycle, task-runner, logging, pruning,
  community-package and external-secrets control surface, plus custom
  image/pull-secret/extra-volume/extra-env support and OpenTelemetry and
  metrics observability.
- **Optional off-cluster access** to the PostgreSQL read-write endpoint and the
  n8n metrics endpoint as `LoadBalancer` Services, off unless an address is
  named. Neither adds authentication.
- `examples/homelab`, `examples/homelab-cloudflare`, `examples/homelab-godaddy`
  and `examples/homelab-split-ingress`.
- `modules/cluster-capacity/` and `modules/tls-letsencrypt/` submodules.
- `docs/operations.md`, `docs/troubleshooting.md`, `docs/post-deployment.md`,
  `docs/upgrading-n8n.md`.

[Unreleased]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/compare/0.6.0...HEAD
[0.6.0]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.6.0
[0.5.1]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.5.1
[0.5.0]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.5.0
[0.4.1]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.4.1
[0.4.0]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.4.0
[0.3.1]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.3.1
[0.3.0]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.3.0
[0.2.1]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.2.1
[0.2.0]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.2.0
[0.1.0]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.1.0
[0.0.1-beta.5]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.0.1-beta.5
[0.0.1-beta.4]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.0.1-beta.4
[0.0.1-beta.3]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.0.1-beta.3
[0.0.1-beta.2]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.0.1-beta.2
[0.0.1-beta.1]: https://github.com/TpyoKnig/terraform-kubernetes-n8n/releases/tag/0.0.1-beta.1
