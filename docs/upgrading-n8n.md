# Upgrading n8n

This covers bumping the deployed n8n version on an existing deployment. It does not cover upgrading this module or its providers; see [Stability and versioning](../README.md#stability-and-versioning).

## `kubernetes` provider requirement `~> 2.0` -> `~> 3.3`

Not an n8n version change, but something an existing deployment's own root
module needs to account for on its next `terraform init`. This module's
`required_providers` constraint on `hashicorp/kubernetes` changed from
`~> 2.0` to `~> 3.0` (alongside `hashicorp/time`'s to `~> 0.14`), matching
the AWS, Google and Azure siblings, and was later raised to `~> 3.3` for the
namespace rename below.

**Effect on an existing deployment:** if your own root module also declares
a `kubernetes` provider requirement, for example at `~> 2.0` or `~> 3.0`,
and that range does not admit `~> 3.3`, `terraform init` fails with a version
constraint conflict. Widen your own constraint to `~> 3.3` (or an unconstrained
range) before picking up this module version. If you never declared your own
`kubernetes` requirement and only relied on this module's, nothing to do
beyond letting `terraform init -upgrade` resolve the new provider version.

The next `terraform plan`/`apply` prints a cosmetic "Deprecated Resource"
warning for four `kubernetes_secret` resources (`n8n`, `n8n_db`, `n8n_redis`,
`n8n_ca_bundle`): kubernetes provider 3.x deprecates the unversioned
resource types in favor of their `_v1` equivalents. No plan diff and no
object changes follow from the warning alone. The module does not rename the
Secrets: the provider has no `moved` support for that rename
(`hashicorp/terraform-provider-kubernetes` issue #2812), and renaming
without one would destroy and recreate them.

## `kubernetes_namespace` renamed to `kubernetes_namespace_v1`, provider `~> 3.3`

The namespace the module creates (`create_namespace = true`) and the
namespace each example's `storage.tf` owns are now `kubernetes_namespace_v1.n8n`,
each behind a `moved` block. The module's `kubernetes` constraint is
`~> 3.3`: 3.3.0 is the first release where the `_v1` namespace supports
`moved` from the unversioned type. Older 3.x releases fail the plan with
`Move Resource State Not Supported`.

**Effect on an existing deployment:** `terraform init -upgrade`, then plan.
The namespace appears as moved, with no destroy. Confirm that before
applying: a plan that destroys a namespace is never routine. A one-time
in-place update for explicitly empty `metadata` maps is expected and safe.

Before upgrading an existing example, find where its namespace sits in state:

```bash
terraform state list | grep kubernetes_namespace.n8n
```

Then run the `terraform state mv` from the example's `storage.tf` for
whichever address exists: `module.n8n.kubernetes_namespace.n8n[0]` (module-owned,
every deployment with `shared_storage_class` unset) or
`kubernetes_namespace.n8n[0]` (example-owned and indexed). Both move to the
unindexed `kubernetes_namespace.n8n`. Run it before upgrading: `state mv`
cannot change a resource's type, so it targets the old address, and the
`moved` block then renames it to `kubernetes_namespace_v1.n8n` on the next
apply. Skipping it plans a destroy and recreate of the namespace. A namespace
already at the unindexed `kubernetes_namespace.n8n` needs no `state mv`.

## Version inputs

| Variable | Controls | Default |
| --- | --- | --- |
| `n8n_chart_version` | The [n8n Helm chart](https://github.com/n8n-io/n8n-hosting/tree/main/charts/n8n) version, which determines the chart's templates, defaults, and which values it accepts. Must be chart major `2` or higher; later majors require manual compatibility verification because the module's values target chart 2.0 and its n8n-version guard covers only major 2. | `"2.0.0"`, pinned |
| `n8n_image_tag` | The n8n application image tag actually running inside the pods. Readable versions must be n8n `3.x` while the chart is `2.x`; custom or unreadable tags are not checked by this guard and require manual version verification plus a matching runner tag. | `"3.7.6"`, pinned |
| `n8n_task_runner_image_tag` | Task runner image tag; keep aligned with the underlying n8n version when using a custom application tag. | `null`, meaning the application image tag |

Bumping the image tag alone gets you a new n8n version without changing the chart's templates or value schema. Bumping the chart version can also change what values the chart accepts, so treat it as the larger-blast-radius change of the two.

The image tag is pinned rather than left to the chart, and setting `n8n_image_tag = null` hands it back. Do that only if you have a reason to: before chart 1.12.0 the chart's own default was the floating `stable` tag, resolved per node at pull time under `IfNotPresent`, so a node holding a cached layer could keep serving whatever it pulled whenever that was. From chart 1.12.0 on, an unset tag resolves to the pinned chart's own appVersion instead (3.4.1 for chart 2.0.0) - a fixed version, but still not one this module's own CHANGELOG controls, so a chart bump with the tag left null moves the running n8n version silently along with it.

### Before bumping the runners image

`task_runners_config.tf`'s `kubernetes_config_map_v1.task_runners_config`
mounts a launcher config (`n8n-task-runners.json`) that replaces the
`n8nio/runners` image's own config entirely, including the interpreter and
entrypoint paths (`/usr/local/bin/node`,
`/opt/runners/task-runner-python/.venv/bin/python`) that belong to that
image. A runners-image release that moves any of those paths breaks both
the JavaScript and Python runners at once, with nothing pointing at this
file as the reason, because the mounted config silently wins over the
image's own. Before bumping `n8n_task_runner_image_tag` (or `n8n_image_tag`
when it also moves the runner, see above), pull the new image and extract
its own copy of the launcher config to diff against what this file renders:

```bash
docker create --name n8n-runners-check n8nio/runners:<new-tag>
docker cp n8n-runners-check:/etc/n8n-task-runners.json ./new-runners-config.json
docker rm n8n-runners-check
diff \
  <(jq -S 'del(.. | .["allowed-env"]?, .["env-overrides"]?)' ./new-runners-config.json) \
  <(jq -S 'del(.. | .["allowed-env"]?, .["env-overrides"]?)' <<< "$(kubectl get configmap -n <namespace> <release>-task-runners -o jsonpath='{.data.n8n-task-runners\.json}')")
```

This filters out `allowed-env` and `env-overrides` before diffing: this
module's rendered config always carries those two keys, by design (see
`task_runners_config.tf`), while the stock image's own shipped config does
not, so an unfiltered diff can never be clean regardless of whether
`command`, `args` or any path field actually changed. A clean filtered diff
means the bump is safe; a difference means this module's rendered config
needs updating alongside the tag. Chart 2.0 mounts the same ConfigMap through
`taskRunners.customConfig` on the worker pods only (main carries no runner in
queue mode), so the check is unchanged there. The module's file already carries
the `--no-experimental-webstorage` argument the n8n 3.x runners image has; see
"Chart 1.21.0 to 2.0.0" below.

## Valkey restarts during the upgrade

On an existing deployment that uses the in-cluster Valkey, expect the Valkey
pod to be replaced once in the same apply: the chart bump from `0.11.0` to
`0.12.0` changes its image, and this module renders the Valkey Deployment with
the `Recreate` strategy (a rolling update cannot work against the single
`ReadWriteOnce` volume), so the old pod stops before the new one starts.

Measured upgrading a deployment from the last public release (`0.3.1`) to this
version: the Valkey replacement took 32 to 37 seconds to become ready, the main
and both worker pods crashed once on Redis loss and restarted, and the webhook
host returned errors for about 59 seconds (50 of 94 requests sent once a
second). An earlier run that also changed other settings in the same apply saw
21 seconds and 37 seconds, so treat these as the order of magnitude, not a
promise.

n8n gives up on Redis after `n8n_redis_timeout_threshold`, which is about 11
seconds of outage at its default, and then exits and restarts. The same upgrade
also rolls every n8n pod for the chart bump.

To avoid it, upgrade in a quiet window. To soften it, raise
`n8n_redis_timeout_threshold` (60000 rode out a 48 second outage in this
module's measurements, see that input's description) in an apply of its own
before the upgrade, so the n8n pods already tolerate the Valkey restart when it
happens. Jobs that are still waiting in the queue are not lost: they live in
Valkey's data, which survives on its volume, and with
`valkey_append_only_enabled` they survive a crash as well. An execution a
worker had already claimed when the pods went down is different: n8n sets
Bull's `maxStalledCount` to 0, so a claimed job that is interrupted is not
retried.

## Valkey chart `0.12.0` -> `1.0.0` (this module's current pin)

1.0.0 renames the keys this module sets on `helm_release.valkey`:
`dataStorage.enabled` / `.requestedSize` / `.className` move to
`persistence.enabled` / `.size` / `.storageClass`, and `valkeyConfig` (used
only when `valkey_append_only_enabled = true`) moves to `extraConfig`. The
chart refuses to render while the old keys are set, so this is not optional:
`redis_valkey.tf` now emits the 1.0.0 names. Verified by rendering both
chart versions' values through the real chart with `helm template`: the PVC
name, the Deployment name, its label selector, and the Service name are all
unchanged, so an existing PVC is kept and the release upgrades in place
rather than being recreated under a new name.

**Effect on an existing deployment:** the Valkey Deployment rolls once,
same as every chart bump (`deploymentStrategy = "Recreate"`, so a brief
queue outage; see "Valkey restarts during the upgrade" above). PVC
`<release>-valkey` is kept, not recreated: the two renamed containers go
from `<fullname>` / `<fullname>-init` to `valkey` / `init`, and this
module's deployment, which does not enable metrics, gains no new `metrics`
container (the chart only names the container that way while
`metrics.enabled = true`). A readiness probe is now enabled by default
(`readinessProbe.enabled: true`), taking a pod out of the Service once it
stops answering `PONG`. Neither needs a module change. This exact migration
was run against a live homelab deployment adopted into Terraform state
(production `n8n-redis` release): `dataStorage` moved to `persistence` with
the same PVC (`n8n-redis-valkey`) kept, confirming the chart's own claim
that PVC names do not depend on the rename.

## `n8n_execution_concurrency_limit` default `100` -> `-1`

Not a chart or image bump, but it changes behavior on the next apply same as
one. n8n 2.44.5's `worker.ts` reads `N8N_CONCURRENCY_PRODUCTION_LIMIT` before
the worker's own `--concurrency` flag, and only falls back to the flag when
that env var is `-1`. With the module's old default of `100`, every worker
independently ran at its own concurrency ceiling of 100 regardless of
`n8n_worker_concurrency`, so an already-running worker could absorb an
entire burst well under 100 jobs by itself before KEDA had scaled anything:
queue depth never crossed `n8n_worker_keda_jobs_per_replica`, and replicas
added afterward found nothing left to pull.

**Effect on the next apply:** effective per-worker concurrency drops from
100 to `n8n_worker_concurrency` (default `10`), and every worker pod rolls
once as its env changes. Before applying, size `n8n_worker_concurrency` and
`n8n_worker_keda_min_replicas` / `_max_replicas` for the new effective
ceiling, `replicas x n8n_worker_concurrency`. Set
`n8n_execution_concurrency_limit = 100` to keep the previous behavior. See
[`docs/operations.md` → Worker autoscaling](./operations.md#how-worker-concurrency-and-scale-out-interact).

## Chart 1.10.0 -> 1.17.0

Behavior that changed on this bump, verified by rendering this module's values through both chart versions (`tests/scripts/check-n8n-chart.sh`):

- **Worker replica count resets once, on the first upgrade.** Chart 1.13.0 stopped rendering `spec.replicas` on the worker Deployment once an autoscaler owns the count (KEDA with real triggers, or the CPU HPA while KEDA is off) - a condition this module's worker always satisfies. Kubernetes defaults an omitted `spec.replicas` to 1 only on create, but the first `helm upgrade` onto this chart version removes the key from the manifest it applies, and the worker pool drops to 1 replica until the autoscaler notices and scales it back to the configured floor. Expect a brief dip in worker capacity right after the upgrade, not a stuck deployment; no input change is needed.
- **Main pods no longer carry the task-runner sidecar.** With `n8n_task_runners_enabled = true`, the sidecar now runs on worker pods only, since this module always runs in queue mode (main offloads execution to workers). This only matters if something outside the module assumed the main pod had one; the module's own wiring (`n8n_task_runner_*` inputs, the task-runner ConfigMap) was already written for the worker-only case.
- **`n8n_main_pdb_enabled = true` no longer creates a PodDisruptionBudget.** Chart 1.16.0 gates `pdb.yaml` on main running more than one replica, which this module never does, so the object this input used to risk (wedging a node drain at `minAvailable = 1` against one replica) simply does not render anymore. The input is unchanged and still false by default.
- **An unset `n8n_image_tag` now resolves to the chart's appVersion, not `stable`.** See the note above the table.
- **The chart's own webhook Ingress now routes `/mcp`.** This module's supplementary `kubernetes_ingress_v1.n8n_mcp` resource, which existed only to cover that gap, was removed: Terraform destroys it on the first apply after this bump for any deployment with `create_ingress = true`. Nothing to configure; this is a one-time, expected resource deletion in the plan.
- **`N8N_WEBHOOK_URL` replaces `WEBHOOK_URL`** as the chart-rendered env var name (n8n deprecated the old one as of n8n 2.35.0). Only relevant if you read it off a running pod directly; the `n8n_webhook_url` output and every workflow-facing behavior are unchanged.
- **Worker readiness and liveness probes now check real health, not just process existence.** Chart 1.17.0 flips `redis.healthCheck.enabled`'s own default to `true` (n8n-io/n8n-hosting#233), which this module does not override, so the worker's readiness probe moves from an always-passing `pgrep -f 'n8n worker'` exec check to an `httpGet` probe against `/healthz/readiness` (gated on the worker's own DB and Redis connection), the liveness probe moves to `httpGet` `/healthz`, and a new startup probe (up to 300s, `failureThreshold: 30` at `periodSeconds: 10`) holds off liveness while database migrations run. **Effect on the next apply:** every worker pod rolls once as its probes and the new `QUEUE_HEALTH_CHECK_ACTIVE` env var change. A worker that was previously marked Ready the instant its process started now waits for its own DB/Redis connection first, which is the intended behavior but means a cold worker can take slightly longer to receive its first job after a rollout or scale-up.

## New PodDisruptionBudgets for the webhook processor and worker

`n8n_webhook_pdb_enabled` and `n8n_worker_pdb_enabled` (both default `true`)
now create `kubernetes_pod_disruption_budget_v1.n8n_webhook` and
`kubernetes_pod_disruption_budget_v1.n8n_worker`, each with
`maxUnavailable = 1`. The n8n chart renders a budget for the main pods only,
and only when main runs more than one replica, which this module never does,
so before this change a voluntary node drain (a Talos node upgrade,
cluster-autoscaler scale-down, `kubectl drain`) could stop every webhook
processor, or the only worker, in the same second.

**Before upgrading**, run `kubectl get pdb -n <namespace> -o yaml` and
compare each budget's `spec.selector` with the labels on your webhook
processor and worker pods (`app.kubernetes.io/name: n8n`,
`app.kubernetes.io/instance: n8n`, `app.kubernetes.io/component:
webhook-processor` or `worker`). If a budget you already run selects them,
set the matching `n8n_webhook_pdb_enabled` or `n8n_worker_pdb_enabled` to
`false` before applying: once a second budget selects the same pod, the
Eviction API rejects every eviction of it even if both budgets would allow a
disruption, so drains and scale-downs stall or fail. A budget you own named
`n8n-webhook-processor` or `n8n-worker` in the namespace makes the apply fail
with "already exists" instead.

**Effect on an existing deployment:** two new resources on the next apply, no
Helm diff. `maxUnavailable` rather than `minAvailable`, so a one-replica
Deployment can still be evicted whole: at the default
`n8n_worker_keda_min_replicas = 1` the worker budget protects nothing until
KEDA (or the CPU HPA) runs two or more workers. For scale-to-zero, set
`k8s_keda_installed = true` and
`n8n_worker_keda_min_replicas = 0`, with an empty queue and worker pause
disabled. KEDA can then scale the Deployment to zero pods; the budget selects
nothing and blocks nothing. Without that KEDA attestation, Terraform rejects a
minimum of zero during validation. A positive `n8n_worker_keda_paused_replica_count`
instead holds the requested count while pause is enabled. Voluntary-disruption
guard only: a node can still be force-removed after a drain timeout without
honoring either budget.

## Chart 1.17.0 -> 1.20.0

Diffed the two versions' `values.yaml`, `values.schema.json` and `templates/`
directly (`tests/scripts/chart-values-diff.sh 1.20.0`, run from the previous
commit, before the pin below moved to `1.20.0`; the script compares the
candidate version against whatever `n8n_chart_version` currently defaults
to, so running it after the pin moves would compare `1.20.0` against
itself). Only two real changes, both additive:

- **`keda.worker.advanced` and `keda.webhookProcessor.advanced` are now real
  values paths**, rendered straight into the matching `ScaledObject`'s
  `spec.advanced` (`templates/scaledobject-worker.yaml`,
  `templates/scaledobject-webhook-processor.yaml`). Chart 1.17.0 exposed no
  such path; see the comment on `local.k8s_values_keda` in `locals.tf`. This
  module does not set either key yet, so behavior is unchanged: the worker's
  scale-down stabilization window is still Kubernetes' own HPA default
  (~300s). A caller-facing input for it is future work, not required by this
  bump.
- **`config.deploymentArtifact` is a new telemetry-only key**, rendered as
  `N8N_DEPLOYMENT_ARTIFACT` and defaulting to `helm-chart/<chart version>`
  when unset. This module does not set it; no effect on a running
  deployment beyond the new env var's value.

Everything this module actually relies on is unchanged: the chart's
appVersion moves from `2.44.5` to `2.48.5` (`n8n_image_tag`'s own default
moves further, to `2.48.8`; see "Version inputs" above), the five webhook
path prefixes (`/webhook`, `/webhook-waiting`, `/form`, `/form-waiting`,
`/mcp`) routed by the chart's own Ingress are the same five,
`templates/pdb.yaml`'s main-replica-count gate is untouched, and every
`tests/scripts/check-n8n-chart.sh` scenario (worker probes, task-runner
sidecar placement, worker replica omission, the null-tag appVersion
fallback, `N8N_WEBHOOK_URL`, `/mcp` routing, the CA-bundle mount, Postgres
TLS env, heap size, credentials-overwrite, DNS config, worker concurrency,
pruning cadence) passes unchanged against chart 1.20.0.

n8n itself moves from `2.44.5` to `2.48.8`. The only behavior change across
that span worth calling out here is 2.45.0's durable scheduler, on by
default since that release: "every N seconds"/"every N minutes" schedules
now fire relative to when the workflow was published rather than on clock
boundaries, and the `N8N_ENV_FEAT_SKIP_DURABLE_SCHEDULER` escape hatch is
gone. Nothing about webhook routing changed in any of 2.45.0 through
2.48.8 (checked `packages/cli/src/abstract-server.ts` at both ends of the
range: the same path list enables production webhooks), so
`local.n8n_webhook_path_prefixes` needs no change.

## Chart 1.20.0 -> 1.21.0

Diffed the two versions' `values.yaml`, `values.schema.json` and
`templates/` directly (`tests/scripts/chart-values-diff.sh 1.21.0`, run
from the previous commit, before the pin below moved to `1.21.0`): no
differences at all. The only thing the chart release changes is its own
`Chart.yaml` (`version: 1.21.0`, `appVersion: 2.49.6`, and the two image
tags under `annotations.artifacthub.io/images`); every template file is
byte-identical to `1.20.0`.

The chart's appVersion moves from `2.48.5` to `2.49.6`; `n8n_image_tag`'s
own default moves to match, to `2.49.6` (see "Version inputs" above). The
five webhook path prefixes routed by the chart's own Ingress are
unchanged, `templates/pdb.yaml`'s main-replica-count gate is untouched,
and every `tests/scripts/check-n8n-chart.sh` scenario passes unchanged
against chart 1.21.0, which is expected given the template diff above.

n8n itself moves from `2.48.8` to `2.49.6` (n8n@2.49.0 through n8n@2.49.6).
Read through every intervening release's notes: no webhook routing,
task-runner, or worker-concurrency change in any of them.
`tests/scripts/check-webhook-routes.sh` confirms
`local.n8n_webhook_path_prefixes` still covers exactly the routes n8n
2.49.6 registers, and `packages/cli/src/commands/worker.ts` reads
`N8N_CONCURRENCY_PRODUCTION_LIMIT` before `--concurrency` identically at
2.48.8 and 2.49.6, so `n8n_worker_concurrency` /
`n8n_execution_concurrency_limit`'s interaction (see
`docs/operations.md`) is unaffected.

## Chart 1.21.0 to 2.0.0 (n8n 2.49.6 to 3.4.1)

This section documents the original chart 2.0 upgrade. The live run below
verified n8n 3.4.1, before the module's current 3.7.6 default; it is not
verification of the 3.7.6 image.

`n8n_chart_version` now defaults to `"2.0.0"` (was `"1.21.0"`) and
`n8n_image_tag` to `"3.7.6"` (was `"2.49.6"`), independently of the chart's
`appVersion` of `"3.4.1"`, both at the existing default `n8n_chart_repository`
(`oci://ghcr.io/n8n-io/n8n-helm-chart`). **This upgrade moves n8n from 2.x to
3.x, which is one-way**; read "Before you apply" below first. The module's Helm
values now target chart 2.0's input schema
([n8n-io/n8n-hosting#250](https://github.com/n8n-io/n8n-hosting/pull/250)):
environment variables are per-component maps (`env.shared`, `env.worker`,
`env.taskRunner`) rather than the 1.x `config.extraEnv`-style lists, and the
chart's `values.schema.json` rejects any key it does not know, so there is no
1.x compatibility path. The change is adapted from
[n8n-io/terraform-aws-n8n#206](https://github.com/n8n-io/terraform-aws-n8n/pull/206)
and [#224](https://github.com/n8n-io/terraform-aws-n8n/pull/224), and the
chart's own
[UPGRADING.md](https://github.com/n8n-io/n8n-hosting/blob/main/charts/n8n/UPGRADING.md);
this module is Community edition only, so the licence and multi-main parts of
those do not apply.

**What changes for you, at a glance.** Each item is covered below.

- **n8n moves to 3.x, and its database migration is one-way.** Back up first.
  See "n8n 3.0".
- **A failed upgrade no longer rolls itself back** (`n8n_helm_atomic`, default
  `false`). See "Failed upgrades no longer roll back by themselves".
- **JavaScript Code node tasks stop after 60 seconds**, n8n 3.0's default,
  instead of the 300 the module used to pin. Set
  `n8n_task_runner_timeout = 300` to keep the old limit. See "n8n 3.0".
- **The task runner token moves to its own Secret**, `n8n-task-runner-token`,
  and is a new token. See "Task runner token Secret".
- **`n8n_extra_env` and `n8n_extra_env_from_secret` reject more names**, no
  longer expand `$(VAR)`, and their values become readable from ConfigMaps. See
  "Environment variables".
- **`n8n_worker_concurrency` defaults to `null`.** The effective default does
  not change. See "Concurrency".
- **Pods lose their Kubernetes API token and service links**, and the chart no
  longer creates a Role. See "Pod defaults".
- **Chart `1.x` and `2.0.0-rc.N` are rejected at plan.** With chart major 2,
  a readable n8n image version below 3.0 is also rejected; chart majors above 2
  and unreadable or null image tags are not checked by this guard. See "Do not
  pin an n8n 2.x image".

### Before you apply

1. In n8n 2.x, open **Settings > Migration Report** as an instance owner or
   admin, and fix what it marks "Upgrade blocked" and "Executions will fail".
   See n8n's [Migration Report guide](https://docs.n8n.io/changelog/v30-migration-tool)
   and [3.0 breaking changes](https://docs.n8n.io/changelog/v30-breaking-changes/).
2. Back up the database, and keep the encryption key with the backup. A
   restored database cannot be decrypted without the key it was encrypted
   with. With `postgres_backend = "cnpg"`, `kubectl cnpg backup` or a
   `pg_dump` against the rw Service both work; with `"external"`, use whatever
   your database offers. Verify the backup restores. When
   `n8n_encryption_key_secret_ref` is unset, the key is available with:

   ```bash
   kubectl get secret n8n-secrets -n <namespace> \
     -o jsonpath='{.data.N8N_ENCRYPTION_KEY}' | base64 -d
   ```

   When `n8n_encryption_key_secret_ref` is set, read the caller-owned Secret
   named by its `name` attribute instead (its key is always
   `N8N_ENCRYPTION_KEY`):

   ```bash
   kubectl get secret <secret-name> -n <namespace> \
     -o jsonpath='{.data.N8N_ENCRYPTION_KEY}' | base64 -d
   ```

3. Check the n8n 3.0 changes below that the module does not handle for you.
4. If your database is large, consider raising `n8n_helm_timeout` (default 600
   seconds) for this apply: n8n 3.0 runs its migrations when the first main
   pod starts, and the apply fails if the release is not ready within the
   timeout.
5. Leave `n8n_helm_atomic` at `false` (see below), and plan the apply for a low
   traffic window. By default, main uses `Recreate`, so the editor and API are
   unavailable from the moment the old main stops until the new one is ready,
   and every n8n pod rolls once. If `n8n_main_strategy` is `RollingUpdate` or
   the Helm overlay changes the strategy, main pods can overlap and outage
   behavior differs; do not use that strategy across this one-way migration.

### n8n 3.0

What n8n 3.0 changes, and what the module does about it:

- **Code node task timeout** drops from 300 to 60 seconds for JavaScript
  tasks; Python tasks already stopped at 60 in n8n 2.x. Earlier module
  versions pinned `n8n_task_runner_timeout` at `300`. It now defaults to
  `null`, so n8n's own 60 seconds applies, and a Code node task that runs
  longer than a minute fails. Set `n8n_task_runner_timeout = 300` to keep the
  JavaScript limit you had, which also raises Python to 300. When it is set,
  the module sends it to the task runner sidecar through `env.taskRunner` as
  well as to n8n through `env.shared`, because the runner applies the limit
  too and `env.shared` does not reach the sidecar. (This part is
  [#224](https://github.com/n8n-io/terraform-aws-n8n/pull/224); the 60 second
  limit itself is n8n 3.0's.)
- **Compression node limits** drop to 256 MiB decompressed and 1,000 archive
  entries, and **unverified community packages** are no longer installed or
  loaded. The module leaves these to n8n. To keep the n8n 2.x behavior, set
  `n8n_compression_max_decompressed_size_bytes = 2147483648`,
  `n8n_compression_max_zip_entries = 5000` and
  `n8n_unverified_packages_enabled = true`.
- **Managed community packages.** With `N8N_COMMUNITY_PACKAGES_MANAGED_BY_ENV`
  set to `true`, an unverified package in `N8N_COMMUNITY_PACKAGES` stops main
  from starting, not just that package from loading. Set
  `n8n_unverified_packages_enabled = true`, or remove the package from the
  list, before you apply.
- **SSRF protection** is still off by default. If you turned it on
  (`N8N_SSRF_PROTECTION_ENABLED=true`), its default block list now also blocks
  `100.64.0.0/10`, `::/128`, `2002::/16` and `64:ff9b::/96`. Some pod networks
  use `100.64.0.0/10`. Add any range your workflows call to
  `N8N_SSRF_ALLOWED_IP_RANGES`.
- **Content-Security-Policy** is enforced, where n8n 2.x only reported
  violations, and **Chat Hub** is off. The module has no inputs for these. Use
  `n8n_extra_env` if you need the n8n 2.x behavior: `N8N_CONTENT_SECURITY_POLICY`
  set to `{}` with `N8N_CONTENT_SECURITY_POLICY_REPORT_ONLY` set to `default`
  restores report-only mode, and adding `chat-hub` to `N8N_ENABLED_MODULES`
  turns Chat Hub back on (do not also list it in `N8N_DISABLED_MODULES`; the
  module sets that name from its own inputs when they disable a module). Scripts
  that do not carry n8n's nonce stop running under an enforced policy,
  including snippets an ingress controller or CDN injects into the page. Chat
  Hub is removed in n8n 4.
- **Encryption key rotation** is on. On its first start, main creates a data
  key in the database, and exits if its database user cannot. The CNPG owner
  the module creates can. With `postgres_backend = "external"`, make sure the
  user n8n connects as can write to n8n's tables, as it already must for
  migrations.
- **Removed variables.** n8n 3.0 no longer reads `N8N_DB_PING_TIMEOUT` (use
  `db_ping_timeout_ms`, which sets `DB_PING_TIMEOUT_MS`),
  `N8N_WORKFLOW_TAGS_DISABLED`, `N8N_PRE_EXECUTE_ERROR_CREATES_EXECUTION`,
  `N8N_MIGRATE_FS_STORAGE_PATH`, `N8N_AGENTS_SKILLS_HUB_ENABLED`,
  `N8N_ENV_FEAT_CRED_SHARING`, `N8N_INSTANCE_AI_LOCAL_GATEWAY_DISABLED` and
  `N8N_INSTANCE_AI_GATEWAY_API_KEY`. Remove any of them from `n8n_extra_env`.
  The module does not reject them; n8n logs a warning for most of them.
  `N8N_DEFAULT_BINARY_DATA_MODE=default` also no longer exists; the module
  only ever sets `filesystem`.
- **Python in task runners.** The runner image decides whether Python runs, and
  the default `n8nio/runners` image runs it. Chart 2.0 removed
  `taskRunners.nativePythonRunner`, so `n8n_task_runner_python_enabled` now
  acts on the launcher config the module mounts (`task_runners_config.tf`):
  `true` (the default) lists the Python runner in it, `false` leaves it out,
  so Python Code nodes find no runner. JavaScript is unaffected either way.
- **Launcher config.** The module mounts its own `n8n-task-runners.json`,
  which replaces the runners image's. It now adds
  `--no-experimental-webstorage` to the JavaScript runner's arguments, which
  the n8n 3.x runners image has, and forwards
  `N8N_RUNNERS_GRACEFUL_SHUTDOWN_TIMEOUT` (both runners) and
  `N8N_RUNNERS_SHUTDOWN_FORCE_KILL_MARGIN` (JavaScript) to the runner process.
  Nothing to do for the module's own config; the pre-bump check in "Before
  bumping the runners image" above still applies to the next runners release.
- **Image contents.** The n8n image no longer includes GraphicsMagick. A
  derived image or an Execute Command node that calls `gm` needs it installed
  in your own image.
- **Storage directory.** On its first start, n8n 3.0 renames
  `/home/node/.n8n/binaryData` to `/home/node/.n8n/storage`. The chart mounts
  the whole of `/home/node/.n8n`, so the rename needs no change here. If both
  directories exist n8n does not start; the Migration Report flags that as
  "Both storage directories exist". `n8n_binary_data_path` (filesystem mode) is
  a different directory and is not renamed.

### Do not pin an n8n 2.x image

Chart 2.0.0 sets `N8N_RUNNERS_MODE=external` on main, gives main no runner
token, and no longer sets `OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS`. n8n 3.x
expects that setup. n8n 2.x then tries to start a task runner on main and stops
with a missing-token error, so the main pods never become ready.
`terraform plan` therefore fails (a precondition on `helm_release.n8n`) when
`n8n_image_tag` reads as a version below 3.0, or, for a custom image whose
`n8n_image_tag` carries no version, when `n8n_task_runner_image_tag` does. An
unset `n8n_image_tag` is never checked: the chart's own n8n 3.x applies. Leave
`n8n_image_tag` at its default or set an n8n 3.x version, and do not split the
chart upgrade from the n8n upgrade. This follows from the chart's templates
and n8n's source; the failure itself has not been reproduced. The module also
rejects `n8n_chart_version` of `1.x` (a chart 1.x ignores the `env.*` maps, so
n8n would start with no configuration at all) and the `2.0.0-rc.N` release
candidates (their appVersion is an n8n 2.x whose main cannot start under the
values the module sends).

### Failed upgrades no longer roll back by themselves

Ported from [#224](https://github.com/n8n-io/terraform-aws-n8n/pull/224).
`n8n_helm_atomic` is new and defaults to `false`. Earlier module versions always
ran the n8n Helm release with `atomic = true` and `cleanup_on_fail = true`, so
an upgrade that was not ready within `n8n_helm_timeout` was rolled back
automatically. That rollback restores Kubernetes objects but not the
database, so once n8n 3.x has started it would bring n8n 2.x pods back on a
database they cannot run on. Now a failed upgrade fails the apply and leaves
the release as it is, and `cleanup_on_fail` is always off, so the objects the
new revision created stay in place. Inspect it, then fix the cause and apply
again, or follow [Rolling back](#rolling-back). This is consistent with the
n8n chart's own upgrade guide, which rolls back by hand after a database
restore.

Do not set `n8n_helm_atomic = true` for this upgrade. Once you are on n8n 3.x
you can set it to `true` to get the old behavior back for upgrades that carry
no one-way migration. The flag covers the n8n release only; the Valkey release
stays atomic.

Two provider behaviors to know about on the non-atomic path, both reported
against `hashicorp/helm` 3.3.0, the version this module's lock files pin:

- A failed **first install** is not saved to Terraform state
  ([hashicorp/terraform-provider-helm#1886](https://github.com/hashicorp/terraform-provider-helm/issues/1886)),
  so the next apply fails with `cannot re-use a name that is still in use`.
  The recovery is a `helm uninstall`, and `n8n_helm_atomic = true` on the
  first apply avoids it; see [Troubleshooting](./troubleshooting.md#terraform-apply-failed-first-install-of-n8n-then-cannot-re-use-a-name-that-is-still-in-use).
- Fixing forward after a failed **upgrade** can end with
  `Provider produced inconsistent result after apply` although the upgrade
  went through; see [Troubleshooting](./troubleshooting.md#terraform-apply-provider-produced-inconsistent-result-after-fixing-a-failed-n8n-upgrade).

### Pods and defaults chart 2.0 changes

Every n8n pod rolls once, the same as any chart version bump: the chart's
`helm.sh/chart` label and the rendered environment both change, so main, worker
and webhook-processor pods all get new pod templates in one apply. Besides
n8n 3.0, chart 2.0 changes these defaults, which the module does not set, so
they apply as the chart ships them (verified against the chart's
`UPGRADING.md` and `values.yaml`, not against a live upgrade):

- **No Kubernetes API token in the pods.**
  `serviceAccount.automountServiceAccountToken` is `false` on the pod spec, and
  that wins over the account's own field, including the account the module
  creates for `n8n_image_pull_secrets`. n8n never calls the Kubernetes API.
- **No Role and RoleBinding.** `rbac.create` is `false`, so the chart stops
  creating its Role and RoleBinding that read ConfigMaps and Secrets, and Helm
  deletes both on the upgrade.
- **No service links.** `enableServiceLinks` is `false`, so Kubernetes no
  longer adds `<SERVICE>_SERVICE_HOST` and related variables for each Service in
  the namespace.
- **Security contexts.** `runAsNonRoot: true` and the `RuntimeDefault` seccomp
  profile now sit in the chart's `podSecurityContext.shared`, merged under each
  role; the module sets neither block.
- **NetworkPolicy.** Chart 2.0 renders `networkPolicy.egress` as given and, left
  empty, allows all egress. The module sends the same four rules chart 1.x
  always wrote (DNS, the database port, the Redis port and 443, each to any
  destination), so `n8n_network_policy_enabled = true` behaves as it did. The
  ingress side is the chart's default: the release's own pods and any source on
  the service port.
- **Main strategy.** The module sets `strategy.type` from `n8n_main_strategy`
  (`Recreate` by default), which the chart uses as given. The chart's own
  `Recreate` default for a single `ReadWriteOnce` volume does not apply: the
  module enables no chart persistence.
- **Ingress annotations.** The chart no longer adds annotations for any ingress
  controller. The module already renders its own (`k8s_ingress_annotations`),
  so nothing changes. The webhook `Ingress` is the chart's own and now reads
  `ingress.webhook`, which the module fills.

### Secret contract change

Chart 2.0 reads only `N8N_ENCRYPTION_KEY` from the core Kubernetes Secret (the
one this module creates, `n8n-secrets`, or the one
`n8n_encryption_key_secret_ref` points at). Chart 1.x also read `N8N_HOST`,
`N8N_PORT` and `N8N_PROTOCOL` from it, on main and webhook-processor pods. Chart
2.0 gets the equivalents from `editor.url`, `webhook.url` and `service.port`
instead.

The module-managed Secret keeps writing those three keys, with the same values
as before. Terraform updates the Secret before the Helm release, and a Helm
rollback does not restore a Secret that Terraform owns. Without the keys, a
chart 1.x main or webhook pod that starts during the upgrade (a scale-up or an
eviction) or after a rollback to the 1.x revision would stay in
`CreateContainerConfigError`. If you use `n8n_encryption_key_secret_ref`, keep
those three keys in your own Secret for the same reason until you no longer
need to roll back to chart 1.x. If you do not, nothing needs to change: chart
2.0 ignores keys it does not read.

### Task runner token Secret

Chart 1.x minted the runner's auth token into a Secret of its own,
`n8n-task-runners`, and looked it up on every upgrade. Chart 2.0 never
generates the token and no longer accepts it as a value, and an n8n 3.x worker
with task runners on and no token refuses to start. The module now owns the
credential: `random_password.task_runner_token` generates it once and keeps it
in state, `kubernetes_secret_v1.n8n_task_runner_token` writes it to
`n8n-task-runner-token` (key `N8N_RUNNERS_AUTH_TOKEN`), and
`taskRunners.authToken.existingSecret` points the chart at it. Terraform
creates the Secret before the Helm upgrade. Both exist only while
`n8n_task_runners_enabled = true`.

**It is a new token.** This module never generated one before, so the value in
the old `n8n-task-runners` Secret is not carried over. That does not matter:
the broker and the runner it authenticates are containers in one pod, they read
the same Secret at the same start, and every pod restarts on this upgrade. The
chart's own `n8n-task-runners` Secret is deleted by the release upgrade, so
repoint anything outside the module that read the token from it. The ConfigMap
`n8n-task-runners`, which holds the launcher config the module mounts, is a
different object with the same name and is kept.

### Environment variables

Chart 2.0 renders literal `env` values into one ConfigMap per component (`n8n`
for `env.shared`, then `n8n-main`, `n8n-worker`, `n8n-webhook-processor` and
`n8n-task-runner`), which each container loads with `envFrom`; a `secretKeyRef`
value goes into the container's own env list instead, so only that one key of
the Secret is read. The module builds the maps in `local.n8n_env_shared`,
`local.n8n_env_worker` and `local.n8n_env_task_runner`. The inputs keep their
shapes and reach the same pods; what changes:

- **More names are rejected at plan.** Chart 2.0 fails the render when an env
  map repeats a name the chart computes itself, where chart 1.x rendered a
  second entry that won. These names are now reserved in `n8n_extra_env` and
  `n8n_extra_env_from_secret`, and `terraform plan` fails if they are set:
  - `EXECUTIONS_TIMEOUT` and `EXECUTIONS_TIMEOUT_MAX`: use
    `n8n_execution_timeout` and `n8n_execution_timeout_max`.
  - `EXECUTIONS_DATA_MAX_AGE` and `EXECUTIONS_DATA_PRUNE_MAX_COUNT`: use
    `n8n_pruning_max_age` and `n8n_pruning_max_count`.
  - `EXECUTIONS_DATA_PRUNE`: use `n8n_pruning_enabled`. **If you set
    `EXECUTIONS_DATA_PRUNE = "false"`, replace it with
    `n8n_pruning_enabled = false` in the same change.** Removing it without
    that turns pruning on: the next start deletes executions older than
    `n8n_pruning_max_age` or beyond `n8n_pruning_max_count`. The input is not
    new; what changes is that the env name is now rejected.
  - `N8N_GRACEFUL_SHUTDOWN_TIMEOUT`: use `n8n_termination_grace_period`.
  - `N8N_DEPLOYMENT_ARTIFACT`: set by the chart; remove the entry.

  `EXECUTIONS_DATA_HARD_DELETE_BUFFER`,
  `EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL` and
  `EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL` were already reserved: use
  `n8n_pruning_hard_delete_buffer`, `n8n_pruning_hard_delete_interval` and
  `n8n_pruning_soft_delete_interval`. `N8N_CONCURRENCY_PRODUCTION_LIMIT` is
  rejected whenever `n8n_worker_concurrency` is set or
  `n8n_execution_concurrency_limit` is not `-1`. `N8N_HOST` and `N8N_PROTOCOL`
  are no longer reserved: nothing reads them on chart 2.0, so a name set in
  `n8n_extra_env` simply reaches the pods.
- **`$(VAR)` references are no longer expanded.** Literal values now reach pods
  through ConfigMap data loaded with `envFrom`. Kubernetes expands `$(VAR)` only
  in explicit `env[].value` entries
  ([Kubernetes docs](https://kubernetes.io/docs/tasks/inject-data-application/define-interdependent-environment-variables/)),
  so a value such as `HTTPS_PROXY = "$(HTTP_PROXY)"` arrives as that literal
  text, with no error. Write the full value in each entry instead.
- **Literal values supplied through `n8n_extra_env` are readable from ConfigMaps.**
  Anyone who can read ConfigMaps in the n8n namespace can read them. This
  includes the literal `n8n_otel_exporter_otlp_headers`; values supplied through
  `n8n_extra_env_from_secret` remain secret references. To keep a value in a
  Kubernetes Secret you own, use `n8n_extra_env_from_secret`, or
  `n8n_otel_exporter_otlp_headers_secret_ref` for collector credentials (new in
  this release, ported from #206). Switching does not remove the old value from
  earlier Terraform state versions or Helm release revisions, so rotate
  credentials you supplied as literals.
- **`n8n_extra_helm_values` must not set `config.extraEnv`.** Chart 2.0 retired
  that list and fails the render on it, so the existing plan-time validation
  now says so. To change one variable by hand, set it under `env.shared`,
  `env.worker` or `env.taskRunner`: Helm merges maps, so an overlay replaces
  only the names it sets. A name the chart computes from its own values
  (`N8N_PORT`, `DB_*`, `QUEUE_*`, `EXECUTIONS_*`) fails the render there.
- **Public URLs** reach n8n through the chart's `editor.url` and `webhook.url`,
  always set, instead of the 1.x split-ingress `extraEnv` entries
  (`local.k8s_split_ingress_urls` is gone). The addresses n8n hands out are
  unchanged, including on the split-ingress examples, where `webhook.url` and
  `editor.url` differ.
- **Proxy hops.** Where the module renders an Ingress, chart 2.0 sets
  `N8N_PROXY_HOPS` itself, to 1, on main and the webhook processors and rejects
  it in an env map, so `n8n_proxy_hops` goes through
  `chartEnvOverrides.shared` and `env.worker` there, and through `env.shared`
  otherwise. Every pod type still carries the input's value
  (`local.n8n_chart_sets_proxy_hops`).

### Concurrency

`n8n_worker_concurrency` is nullable and defaults to `null` (was `10`): the
module then omits `queueMode.workerConcurrency`, the chart's own default, so
workers start without a `--concurrency` flag and n8n applies `10`.

**The effective default does not change.** This module already shipped
`n8n_execution_concurrency_limit = -1` (see "`n8n_execution_concurrency_limit`
default `100` -> `-1`" above), under which n8n takes each worker's concurrency
from the `--concurrency` flag, which carried `10`. Now the flag is absent and
n8n's own default, also `10`, applies. Nothing to change unless you set
`n8n_worker_concurrency` yourself, which still works.

Chart 2.0 removed `executions.concurrency.productionLimit` and fails the render
if `queueMode.workerConcurrency` and `N8N_CONCURRENCY_PRODUCTION_LIMIT` both
reach a worker, because n8n takes the limit and ignores the flag. So a non-`-1`
`n8n_execution_concurrency_limit` now reaches workers as
`N8N_CONCURRENCY_PRODUCTION_LIMIT` in `env.worker`, and setting
`n8n_worker_concurrency` together with it fails `terraform plan`. Set one or the
other. `n8n_execution_concurrency_limit` is also `nullable = false` now: an
explicit `null` reads as `-1`.

### Filesystem binary data mode

With `n8n_binary_data_mode = "filesystem"`, chart 2.0 refuses
`N8N_DEFAULT_BINARY_DATA_MODE = filesystem` as a literal in any env map in queue
mode, because it cannot tell that the pods share a disk. This module checks that
at plan time already (the mode needs a writable mount covering
`n8n_binary_data_path`), so the mode is now delivered as a `configMapKeyRef` in
`env.shared` to a ConfigMap the module creates,
`kubernetes_config_map_v1.n8n_binary_data` (`n8n-binary-data`, key
`N8N_DEFAULT_BINARY_DATA_MODE`). `N8N_STORAGE_PATH` stays a literal. The
effective setting is unchanged. A deployment in the default `database` mode
creates neither.

### Check the upgrade

After `terraform apply`:

```bash
helm history n8n -n <namespace>                          # newest revision: deployed
kubectl get pods -n <namespace>                          # every pod Ready
kubectl get configmap -n <namespace> n8n n8n-main n8n-worker n8n-webhook-processor
# When n8n_task_runners_enabled = true:
kubectl get configmap -n <namespace> n8n-task-runner
kubectl get secret -n <namespace> n8n-task-runner-token
kubectl exec -n <namespace> <main-pod> -c n8n-main -- n8n --version   # default 3.7.6; custom/null report resolved n8n version
```

Then check that a Webhook node shows your public address rather than
`localhost`, that a workflow with a JavaScript Code node (and a Python one, if
you use them) runs on a worker, which exercises the task runner and its token,
and that an existing credential still decrypts. `tests/scripts/smoke-test.sh`
covers the webhook and the Code node paths.

### Rolling back from chart 2.0 to the 0.5 line

See [Rolling back](#rolling-back) for the full procedure. In short: a Helm
rollback restores the 1.x manifests but not the database, so once any n8n 3.x pod
has started, going back needs the pre-upgrade backup restored first.

### Mixed revisions during the apply

While the release rolls, old chart 1.x pods keep running beside new ones. Old
pods read keys that chart 2.0 removes from the chart-owned ConfigMap `n8n`
and the chart-owned Secret `n8n-task-runners`. An old container that restarts in
that window (a crash, an eviction, a node drain) can stay in
`CreateContainerConfigError` until the rollout finishes. The module keeps the
Terraform-owned core Secret keys (see "Secret contract change") and a completed
Helm rollback restores the chart-owned objects, so that window closes either
way. The `CreateContainerConfigError` case follows from the two charts'
templates; it has not been observed. The window itself has: see
"Live verification" below. Avoid node drains and node updates until
the release reports `deployed`.

### Live verification

#### n8n 3.7.6 (module 0.6.0)

Applied on the Talos lab (`examples/homelab`, in-cluster CNPG and Valkey, KEDA
installed) from module 0.5.1 (chart 1.21.0, n8n 2.49.6) to module 0.6.0 (chart
2.0.0, n8n 3.7.6):

- n8n's Migration Report for v3, read on 2.49.6 before the apply, listed no
  blocking item.
- The plan was `2 to add, 2 to change, 0 to destroy`, nothing replaced, the
  same as the 3.4.1 run below. The apply took 46 seconds.
- n8n logged `Recorded version change: 2.49.6 -> 3.7.6`. A workflow and an HTTP
  Header Auth credential created on n8n 2.49.6 still ran afterwards, and the
  credential decrypted on a worker: the header it sent matched the value stored
  before the upgrade.
- The editor answered 503 for about 30 seconds. Of 49 requests to a webhook
  polled once a second, 48 returned 200 and one exceeded the client's 5-second
  timeout during the roll; no execution was recorded as failed.
- Every n8n pod rolled once and no container restarted afterwards (restart
  counts stayed at 0), `tests/scripts/smoke-test.sh` passed 36 of 36, and the
  next `terraform plan` was empty.

#### n8n 3.4.1 (historical)

Applied on the Talos lab (`examples/homelab`, in-cluster CNPG and Valkey, KEDA
installed, `hashicorp/helm` 3.3.0) from module 0.5.1 (chart 1.21.0, n8n 2.49.6)
to chart 2.0.0 with n8n 3.4.1:

- The plan was `2 to add, 2 to change, 0 to destroy`, nothing replaced: the n8n
  release in place (chart version, `atomic` and `cleanup_on_fail` to `false`,
  values), the launcher ConfigMap in place, and the new token Secret with its
  `random_password`. The apply took 85 seconds.
- n8n 3.4.1 ran its database migration on main's first start (`Recorded version
  change: 2.49.6 -> 3.4.1`). A workflow and an HTTP Header Auth credential
  created on n8n 2.49.6 still ran afterwards, and the credential decrypted on a
  worker: the header it sent matched the value stored before the upgrade.
  JavaScript and Python Code nodes ran on the worker's runner sidecar with the
  new token.
- The editor answered 503 for about 50 seconds, from the old main stopping to
  the new one becoming Ready (main is `Recreate`, and the node pulled the new
  image cold). A webhook polled once a second returned 200 throughout, because
  the processors roll. For about the same 50 seconds, 2.49.6 workers and
  webhook processors ran beside the migrated database: n8n logged `Detected
  multiple n8n versions in the cluster: 2.49.6, 3.4.1`, and no execution failed.
- No pod restarted, the next `terraform plan` was empty, and the chart deleted
  the Secret `n8n-task-runners` and its Role and RoleBinding, as described
  above.

## Before bumping

1. Read the breaking-changes doc for every major version you're crossing, not just the target: [n8n v2.0 breaking changes](https://docs.n8n.io/2-0-breaking-changes/) and [n8n v3.0 breaking changes](https://docs.n8n.io/changelog/v30-breaking-changes). Jumping from, say, 1.x straight to a 3.x tag means both apply. Crossing 3.0 also means running n8n's Migration Report first; see "Chart 1.21.0 to 2.0.0" above.
2. **An unpinned caller moves to this module's new `n8n_image_tag` default on its next apply, which can be a downgrade.** If your running deployment already set `n8n_image_tag` ahead of this module's own default (deliberately, or because an earlier module version pinned higher and you have not re-pinned since), dropping the override hands the version choice back to whatever this module ships, which is not guaranteed to be newer than what you are running. Before relying on the default, check the version every main and worker pod is actually running (see step 5 under "Bumping" below) against this module's `n8n_image_tag` default in `variables.tf`. If any pod is ahead, either pin `n8n_image_tag` explicitly to the version you intend to run, or treat the drop as a real downgrade: reconcile every pod to the higher schema version first (a mixed main/worker fleet on different n8n versions already risks inconsistent migration state), and take a verified pre-upgrade database backup before applying, the same as any other version change. Helm's `atomic` rolls back Kubernetes resources, never PostgreSQL migrations that already ran.
3. Check whether the target n8n version needs a newer chart version. If the chart's own `values.yaml` schema changed (new keys under `queueMode`, `taskRunners`, etc.), you need `n8n_chart_version` bumped too, not just `n8n_image_tag`. Compare `helm show values oci://ghcr.io/n8n-io/n8n-helm-chart/n8n --version <candidate>` against the version currently pinned.
4. Take and verify a database backup - `kubectl cnpg backup`, a `pg_dump` against the rw Service, or whatever your external Postgres offers. Helm cannot roll back database migrations, and neither can this module: keep the `N8N_ENCRYPTION_KEY` with the backup.

## Bumping

1. Set `n8n_image_tag`, any required `n8n_chart_version`, and, when using a custom application tag, the matching `n8n_task_runner_image_tag`.
2. For a plain `X.Y.Z` `n8n_image_tag` (the common case; this check does not run for `n8n_image_tag = null` or a custom/suffixed tag such as `2.44.5-alpine`, which need a manual comparison of `n8n_webhook_path_prefixes` in `locals.tf` against the `if (this.webhooksEnabled)` block at the n8n version you are actually deploying), run `tests/scripts/check-webhook-routes.sh` (`task webhook-routes`) from a checkout of the module version whose `n8n_image_tag` default matches the tag you are deploying, before applying. The script reads that default from `variables.tf`, not the value in your root module, and downloads its `if (this.webhooksEnabled)` block to compare with `n8n_webhook_path_prefixes` in `locals.tf`, both ways. It is not CI-gated, because it reaches `raw.githubusercontent.com`, so this is the one place it actually runs. If it reports a route no entry covers, add the entry in the same pull request; if it reports an entry that covers no route, remove the stale entry or keep it and name it in `RETAINED_PREFIXES_DEFAULT` (`tests/scripts/check-webhook-routes.sh`) for callers still pinned to an older tag; see [docs/versioning.md](./versioning.md#bump-tiers).
3. `terraform plan` and review the diff and the warnings. Run it without `-compact-warnings`: that flag shortens every warning to a one-line summary, including the ones this upgrade may need you to read in full. A Helm rollback, automatic only with `n8n_helm_atomic = true`, rolls back Kubernetes resources after a failed rollout, not PostgreSQL migrations.
4. `terraform apply`, again without `-compact-warnings`. Watch the main and worker pods through the rollout:

   ```bash
   kubectl get pods -n <namespace> -l app.kubernetes.io/component=main -w
   ```

   ```bash
   kubectl get pods -n <namespace> -l app.kubernetes.io/component=worker -w
   ```

5. Confirm the version actually running matches what you set, on a main pod
   and on every worker pod:

   ```bash
   kubectl exec -n <namespace> <main-pod> -c n8n-main -- n8n --version
   kubectl get pods -n <namespace> -l app.kubernetes.io/component=worker -o name | \
     xargs -I{} kubectl exec -n <namespace> {} -c n8n-worker -- n8n --version
   ```

   A rolling `terraform apply` can leave main and some workers on the new
   tag while other workers are still mid-rollout on the old one. Treat any
   mismatch as a state to finish (wait for the rollout to converge) or
   revert (roll back the tag), not one to leave running: workers on
   different n8n versions can process the same Bull queue with different
   migration and feature assumptions.

## Rolling back

Do not only restore the old tags. If the upgrade ran database migrations, stop n8n and either run `n8n db:revert` on the current version once per reversible migration or restore the pre-upgrade database. Check release notes for irreversible migrations. Then restore the previous chart, application, and task-runner tags and apply. See n8n's [reverting an upgrade](https://docs.n8n.io/deploy/host-n8n/install-options/install-with-npm/#reverting-an-upgrade) guidance.

**Rolling back from chart `2.x` to chart `1.x`.** This module version rejects any chart `1.x` at plan, so setting `n8n_chart_version = "1.21.0"` alone fails. Roll the module back too.

First decide whether the database needs restoring. n8n 3.0 changes the database on its first start, and n8n 2.x cannot run against it afterwards; `n8n db:revert` does not cover this. If any n8n 3.x pod started, assume the database was changed. If the apply failed before any n8n 3.x pod started, for example on a render error or a plan-time failure, the database is unchanged and needs no restore. A restore discards everything written since the backup, so do not restore when you do not need to.

When the database needs restoring:

1. Stop every n8n writer before you restore, including any n8n 2.x pods a Helm rollback brought back (by hand, or automatically with `n8n_helm_atomic = true`). Autoscalers scale a Deployment back up after `kubectl scale`, so first stop them. On the KEDA path (`k8s_keda_installed = true`) pause the worker ScaledObject (`kubectl -n <namespace> annotate scaledobject n8n-worker autoscaling.keda.sh/paused-replicas=0 --overwrite`) and delete the module's webhook-processor HPA (`kubectl -n <namespace> delete hpa n8n-webhook-processor-supplementary`; Terraform recreates it on the next apply). Without KEDA, delete the chart's two HPAs instead (`kubectl -n <namespace> delete hpa n8n-worker n8n-webhook-processor`; Helm recreates them on the next upgrade). There is no main HPA. Then scale the `n8n-main`, `n8n-worker` and `n8n-webhook-processor` Deployments to 0.
2. Restore the database backup you took before the upgrade, with the tool that took it. Use the encryption key the backup was taken with: n8n cannot decrypt the stored credentials with any other key.
3. Continue with the steps below, which restart n8n 2.x.

Then, in every case:

1. Pin the module back to the release you upgraded from (`0.5.1` or earlier): the registry `version`, or the `ref` in a Git `source`. Restore the previous chart, application, and task-runner tags with it, then run `terraform init` so Terraform installs that module version. Do not add `-upgrade`, which can also move your providers.
2. Remove inputs that only this release has, such as `n8n_helm_atomic` and `n8n_otel_exporter_otlp_headers_secret_ref`: the older module does not declare them. Restore the values you changed to adapt to this release, for example `n8n_task_runner_timeout` (the older default was `300`).
3. If you use `n8n_encryption_key_secret_ref`, your own Secret must carry `N8N_HOST`, `N8N_PORT` and `N8N_PROTOCOL` as well as `N8N_ENCRYPTION_KEY`: chart `1.x` requires all four, and the module does not write them on that path. Without `n8n_encryption_key_secret_ref`, the module-managed Secret already carries all four.
4. Run `terraform plan`, review it, and apply. Expect the plan to destroy `random_password.task_runner_token`, `kubernetes_secret_v1.n8n_task_runner_token` and, if you used filesystem binary data, `kubernetes_config_map_v1.n8n_binary_data`, which the older module does not know. Chart `1.x` then mints a task runner token of its own again.
5. If you paused the worker ScaledObject before restoring, unpause it: `kubectl -n <namespace> annotate scaledobject n8n-worker autoscaling.keda.sh/paused-replicas-`. Helm does not remove the annotation, so without this step the workers stay at 0 and the plan still shows no changes.

A Helm-only rollback (`helm rollback n8n -n <namespace>`) restores the chart `1.x` pods, but leaves the Terraform configuration targeting chart `2.x`, so the next `terraform apply` upgrades again. It also does not restore the Terraform-owned `Secret`s and `ConfigMap`s.

If the release is stuck in `pending-rollback` from a failed upgrade, you cannot `terraform apply` your way out of it directly; the release must be unstuck first. See [Recovery from a stuck `pending-rollback` release](./troubleshooting.md#recovery-from-a-stuck-pending-rollback-release).
