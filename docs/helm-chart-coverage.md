# n8n Helm chart value coverage

What this module exposes from the n8n Helm chart, what it sets for you, and
what it leaves alone. Written so you can tell before you start whether the knob
you need is a typed input, a chart default, or something you have to reach
through the escape hatch.

Measured against chart **2.0.0** (`oci://ghcr.io/n8n-io/n8n-helm-chart/n8n`,
source at [n8n-io/n8n-hosting](https://github.com/n8n-io/n8n-hosting/tree/main/charts/n8n)),
which is the version `n8n_chart_version` pins by default. The chart offers 53
top-level keys in `values.yaml` (counting unindented `key:` lines, which is
what `tests/scripts/check-helm-chart-coverage.sh` counts). This module writes
28 of them, plus `podAnnotations`, which the chart's templates and schema
accept but `values.yaml` does not list.

Everything below was measured, not recalled: the values tree was rendered with
`terraform console` (`local.k8s_values_final`, at defaults and with the optional
inputs switched on) and compared with the chart's own `values.yaml` and
`values.schema.json` for `2.0.0`. Two things about chart 2.0 matter for reading
this file. The chart's schema rejects any key it does not know, so a key this
module sends that the chart does not have fails `helm template` rather than
being ignored; `tests/scripts/check-n8n-chart.sh` renders the module's values
through the real chart for that reason. And chart 2.0 retired the 1.x
`config.extraEnv`-style lists in favour of `env.<component>` maps, so every
environment variable row below says which map carries it. The move from
`1.21.0` is described in [`docs/upgrading-n8n.md`](./upgrading-n8n.md).

## What is pinned, and what floats

| | Input | Default | Pinned? |
| --- | --- | --- | --- |
| Chart version | `n8n_chart_version` | `2.0.0` | Yes, and it must be an exact SemVer version with chart major 2 or higher. The Helm provider resolves it literally, not as a constraint; chart `1.x` and `2.0.0-rc.N` are rejected at plan. |
| Chart repository | `n8n_chart_repository` | `oci://ghcr.io/n8n-io/n8n-helm-chart` | Yes. Repoint it at a private mirror if the cluster has no egress to ghcr.io. |
| n8n application version | `n8n_image_tag` | `"3.7.6"` | Yes. Bumping it is a module change with a CHANGELOG entry, on the same policy as the two rows above. Set it to null to hand the choice back to the chart, which ships with an empty tag that resolves to the chart's own appVersion (3.4.1 for 2.0.0; `appVersion: stable` before chart 1.12.0). A tag that reads as an n8n version below 3.0 fails the plan while the chart is `2.x`. |

**Out of the box this module pins the chart and the application**, so the
deployment is reproducible and an upgrade is a one-line diff your CI can raise,
review and roll back, which is the whole point. The module is validated against
the version it defaults to:

```hcl
n8n_chart_version = "2.0.0"    # the chart

n8n_image_tag     = "3.7.6"    # the application, and the module's default
```

Pin a different version whenever you want to move on your own schedule;
`docs/upgrading-n8n.md` covers the order that upgrade has to follow.

The one row to read twice is what `null` costs, because it is still supported
and was the default before 0.3.0. Before chart 1.12.0, a null tag resolved to
the floating `stable` tag, which tracked whatever n8n version was latest at
the moment a node *pulled* the image; since 1.12.0 it resolves to the pinned
chart's own appVersion instead, a fixed version but still not one this
module's own CHANGELOG controls. Either way, the chart hardcodes an
`IfNotPresent` pull policy, so a node holding a cached layer keeps serving
whatever it pulled whenever that was: on the pre-1.12.0 `stable` path, two
pods rescheduled a month apart could come up on different n8n versions, and
an unplanned reschedule onto a node with no cached layer could carry you
across a major boundary such as the n8n 3.0 breaking changes, run the
one-way startup migrations, and leave the rest of the deployment querying the
new schema on the old code. None of that appears in a plan.

## Coverage by chart section

| Chart key(s) | Module coverage |
| --- | --- |
| `image.tag` | Exposed as `n8n_image_tag`, which defaults to a pinned version. Omitted when explicitly set to null, so the chart default applies. |
| `image.pullPolicy` | **Hardcoded** `IfNotPresent`. Not exposed. |
| `image.repository` | Exposed as `n8n_image_repository`. Omitted when null, so the chart's `docker.n8n.io/n8nio/n8n` applies. |
| `image.digest` | Not exposed. |
| `imagePullSecrets` | **Not used.** Chart 2.0 added this top-level value, which renders onto every pod spec. `n8n_image_pull_secrets` takes the other route the chart supports: the module creates the ServiceAccount itself (`kubernetes_service_account_v1.n8n`), attaches the secrets to it and sends `serviceAccount.create = false`, so pods that run as that account pull with them, the task-runner sidecar included. |
| `queueMode.*` | `enabled` is hardcoded true: queue mode is the module's premise, not an option. `workerReplicaCount` is `local.n8n_worker_replica_count`, floored at 1 even when the configured KEDA minimum is 0; only `keda.worker.minReplicaCount` carries the raw minimum. `workerConcurrency` is `n8n_worker_concurrency`, omitted while that is null (the default), so workers start without a `--concurrency` flag and n8n applies its own `10`. The chart fails the render when a worker also gets `N8N_CONCURRENCY_PRODUCTION_LIMIT`; the module rejects that pair at plan. |
| `replicaCount` | Pinned to 1 for the main pool with no input: a second main needs leader election, which n8n gates behind a licence. |
| `strategy` | Exposed as `n8n_main_strategy`, defaulting to **Recreate**. The chart leaves the key empty and only picks `Recreate` itself for a `ReadWriteOnce` volume it manages, which this module never enables, so Kubernetes' own RollingUpdate default would surge a second main on every rollout; `RollingUpdate` here renders `maxSurge: 0`, but the terminating old main can still overlap its replacement. Only `Recreate` avoids overlap. |
| `networkPolicy.*` | `enabled` is `n8n_network_policy_enabled`, defaulting to **false**, matching the chart. `egress` is always sent: the module's own port allowlist (DNS on 53 over UDP and TCP, the configured database port, the configured Redis port, and 443), each rule to any destination. Chart 2.0 renders `egress` as given and, left empty, allows all egress, so without this list the policy would allow everything. The allowlist is a port filter rather than a segmentation policy: those ports reach anywhere and nothing else reaches anything. Kubernetes unions allowances from matching NetworkPolicies, so this broad port allowlist cannot be narrowed by adding a destination-scoped policy. Leave `n8n_network_policy_enabled` off when you own the destination-scoped policy. `ingress` is left at the chart's default (the release's own pods, and any source on the service port). A `check` warns at plan time when it is on alongside an OTLP collector on 4317/4318. |
| `lifecycle.*` | Written for all three pod families. `terminationGracePeriodSeconds` is `n8n_termination_grace_period + n8n_prestop_sleep`, because the kubelet runs preStop inside the grace period and n8n's own shutdown budget only starts once preStop returns. `preStop.command` is a sleep of `n8n_prestop_sleep`, replacing the chart's hardcoded `sleep 10`. |
| `pdb.*` | `enabled` is `n8n_main_pdb_enabled`, defaulting to **false**. The chart only renders the object when main runs more than one replica, which this module never does (no multiMain, `hpa.main` always off), so it does not render at all today regardless of this input. `minAvailable` is left at the chart's `1`. The webhook processor and worker budgets are the module's own resources, see the `n8n_webhook_pdb_enabled` and `n8n_worker_pdb_enabled` inputs. |
| `webhookProcessor.*` | `enabled` is hardcoded true (the chart's own default is false), `replicaCount` is `n8n_webhook_hpa_min_replicas`, and `disableProductionWebhooksOnMainProcess` is hardcoded true. |
| `webhook.url` | Always set, from `n8n_webhook_url` when given and otherwise `https://` plus the ingress host (`local.k8s_webhook_url`). The chart renders it as `N8N_WEBHOOK_URL`. `webhook.enabled` is left at the chart's default. |
| `editor.url` | Always set, to `https://` plus the ingress host while the module renders an Ingress and `n8n_domain` otherwise (`local.k8s_editor_base_url`). The chart renders it as `N8N_EDITOR_BASE_URL`, which n8n builds OAuth redirect URIs from. The two values differ on a split ingress, where webhooks are advertised on another host. |
| `ingress.*` | Exposed as `create_ingress` (enabled), `k8s_ingress_class_name` (className), `k8s_ingress_host` / `n8n_additional_domains` (hosts), and the TLS secret name derived from the hostnames. Annotations come from the computed `k8s_ingress_annotations` local: the module's own proxy-body-size/timeout keys, `cert-manager.io/cluster-issuer` from `k8s_ingress_cluster_issuer` when set, and `k8s_ingress_extra_annotations` merged on top (the actual input for caller-supplied annotations, last write wins). Chart 2.0 sets no controller annotations of its own, so nothing here comes from the chart. `ingress.webhook` carries className, annotations and TLS for the chart's webhook `Ingress`, with no `hosts`, so it ranges over `ingress.hosts`; chart 2.0 has no `sticky` key any more, and session affinity only matters to multi-main. The chart routes five webhook prefixes; the module's `kubernetes_ingress_v1.n8n_webhook_supplementary` routes the rest of `n8n_webhook_path_prefixes`. `n8n_extra_helm_values` can still enable, disable or fully replace the block; see the `n8n_proxy_hops` validation for how the module tells a caller-owned Ingress from its own. |
| `httpRoute.*` | **Not set.** Chart 2.0's Gateway API route is reachable through `n8n_extra_helm_values`. The module reads `httpRoute.enabled` from that overlay only to place `N8N_PROXY_HOPS` correctly (below). |
| `hpa.main` | Always `enabled = false`: only multi-main scales mains. |
| `hpa.worker` | Enabled unless `k8s_keda_installed = true` (a worker scales with KEDA or the HPA, and chart 2.0 fails the render if both are on), bounded by `n8n_worker_keda_max_replicas` and a minimum of `n8n_worker_keda_min_replicas` floored at 1 (the chart's schema rejects `hpa.worker.minReplicas` below 1 even while the HPA is off, and an HPA cannot scale to zero), with a 70% CPU target. |
| `hpa.webhookProcessor` | Exposed through the `n8n_webhook_hpa_*` inputs, but **off while `k8s_keda_installed = true`**. Chart 2.0 only skips its own webhook HPA where KEDA scales the webhook processors, which this module never asks for, so on the KEDA path the module creates `kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor` (`n8n-webhook-processor-supplementary`) itself and switches the chart's off. The chart's HPA template has no `behavior` block, so `n8n_webhook_hpa_scale_up_stabilization_window_seconds` reaches only the module's HPA. |
| `keda.enabled`, `keda.worker` | Rendered only when `k8s_keda_installed = true`. Bounded by the `n8n_worker_keda_*` inputs, with two Redis list triggers (`jobs:wait` and `jobs:active`). `keda.worker.enabled` is left at the chart's default (true). `keda.worker.minReplicaCount` carries `n8n_worker_keda_min_replicas` raw, so `0` scales workers to zero, while `queueMode.workerReplicaCount` and `hpa.worker.minReplicas` are floored at 1 (the chart gates the worker Deployment and `ScaledObject` on `workerReplicaCount > 0`). `keda.worker.pause` and `keda.worker.pausedReplicaCount` are set from `n8n_worker_keda_pause` / `n8n_worker_keda_paused_replica_count`, and only while pause is true. `keda.worker.advanced` (renders `spec.advanced` on the worker `ScaledObject`) is not exposed; the module leaves Kubernetes' own HPA scale-down stabilization window in place. |
| `keda.webhookProcessor` | Not exposed. Queue-depth scaling applies to workers, which are what consume the queue. |
| `database.*` | Exposed. `database.type` is `postgresdb` (chart 2.0 removed `useExternal`: the type alone selects the database), `postgres_backend` selects `cnpg` or `external`, and the `db_*` inputs carry the external endpoint. `passwordSecret` points at the CNPG app Secret, the module's own `n8n-db-secret`, or `db_password_secret_ref`. |
| `database.ssl` | **Mostly not set**, with one conditional exception. Chart 2.0 computes `DB_POSTGRESDB_SSL_ENABLED`, `DB_POSTGRESDB_SSL_CA` and (only when false) `DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED` from this block and fails the render if an env map names them too. On every path that is not delivering a CA the key stays unset and Postgres TLS is wired through `env.shared` (`db_postgresdb_ssl_enabled`, `db_postgresdb_ssl_reject_unauthorized`), so each setting has one source. When `db_postgresdb_ssl_ca_pem` is set and `db_postgresdb_ssl_enabled` is true, the module sets `database.ssl.enabled = true`, `.rejectUnauthorized = true` and `.ca` (`local.postgres_ssl_ca_values` in `locals.tf`); `rejectUnauthorized` is pinned true so the chart never computes that name and `env.shared` stays its only source, and the module drops its own `DB_POSTGRESDB_SSL_ENABLED` entry then. `database.ssl.cert` and `.existingSecret` are not exposed. See [`docs/postgresql-tls.md`](./postgresql-tls.md). |
| `redis.*` | Exposed: `enabled`, `host`, `port`, `username`, `database` (0), `passwordSecret`, and `prefix` (`redis_key_prefix`, omitted when null so Bull's own `bull` default applies; the same input also sets `N8N_REDIS_KEY_PREFIX` and the KEDA `listName`). `redis_backend` selects `valkey` or `external`; the `redis_*` inputs carry the external endpoint. `redis.timeout` is `n8n_redis_timeout_threshold`, omitted when null. Chart 2.0 removed `redis.useExternal`. |
| `redis.worker.*` | `timeout` is `n8n_termination_grace_period`, which the chart renders as `N8N_GRACEFUL_SHUTDOWN_TIMEOUT` on every n8n container (a name the chart owns, so `n8n_extra_env` rejects it). `lockDuration`, `lockRenewTime` and `stalledInterval` are `n8n_queue_worker_lock_duration`, `_lock_renew_time` and `_stalled_interval`, omitted when null. |
| `redis.tls` | Set to true only for an external endpoint with `redis_transit_encryption_enabled`. The chart computes `QUEUE_BULL_REDIS_TLS` from it and fails the render if an env map names it, and the module's KEDA trigger mirrors the same setting. |
| `redis.healthCheck`, `probes.*` | Not set by this module, chart defaults apply. Worker readiness and liveness are real `httpGet` probes against the worker's own `/healthz` and `/healthz/readiness` (port 5678), because `redis.healthCheck.enabled` defaults to true, and a startup probe holds off liveness during migrations. Verified by `tests/scripts/check-n8n-chart.sh`. |
| `redis.dualstack`, `redis.clusterNodes` | Not set. |
| `config.timezone` | Exposed as `n8n_timezone`. |
| `config.deploymentArtifact` | Not exposed. The chart renders `N8N_DEPLOYMENT_ARTIFACT` from it (telemetry only), defaulting to `helm-chart/<chart version>`; the name is reserved so `n8n_extra_env` cannot set it. |
| `env.shared` | The module's primary channel for environment variables reaching every n8n process (main, worker, webhook processor): the module's own entries (Postgres TLS, binary data, proxy hops when no Ingress is rendered, logging, pool size, OpenTelemetry, SMTP, runner timeouts, credentials overwrite, CA bundle path and the rest, built in `local.n8n_env_shared`), then `n8n_extra_env` and `n8n_extra_env_from_secret` merged in last. Chart 2.0 renders every literal into one shared ConfigMap (`n8n`) loaded with `envFrom`, which is why values are readable by anyone who can read ConfigMaps and `$(VAR)` is not expanded. A `secretKeyRef` entry (`n8n_extra_env_from_secret`, `n8n_smtp.password_secret_ref`, `n8n_otel_exporter_otlp_headers_secret_ref`) goes into the container's explicit env list instead. In filesystem binary data mode, `N8N_DEFAULT_BINARY_DATA_MODE` is a `configMapKeyRef` into the module's `n8n-binary-data` ConfigMap, because chart 2.0 refuses the literal in queue mode. |
| `env.worker` | `N8N_CONCURRENCY_PRODUCTION_LIMIT` from `n8n_execution_concurrency_limit` while it is not `-1`, and `N8N_PROXY_HOPS` from `n8n_proxy_hops` when the chart computes that name for main and the webhook processors. No other caller input reaches it. Chart 1.x's `queueMode.workerExtraEnv` is gone. |
| `env.taskRunner` | `N8N_RUNNERS_TASK_TIMEOUT` from `n8n_task_runner_timeout` when it is set, the same value `env.shared` then carries: the runner applies the limit too, while `env.shared` does not reach the sidecar. Empty by default (`n8n_task_runner_timeout = null`), so n8n's own default applies to both. |
| `env.main`, `env.webhookProcessor` | Not exposed. |
| `chartEnvOverrides.shared` | `N8N_PROXY_HOPS` only, and only while the module renders an Ingress or the overlay enables `httpRoute`: the chart then sets that name to 1 itself and rejects it in an env map, so the module replaces the chart's value on purpose. The other components are not exposed. |
| `envFrom.*` | Not exposed. Loads a whole caller-managed ConfigMap or Secret after the chart's own per-component ones, winning over them with no clash detection and no pod roll on change. |
| `executions.*` | Exposed: `n8n_execution_timeout` / `_timeout_max` (timeout, timeoutMax), `n8n_executions_data_save_*` (`data.*`), and `n8n_pruning_enabled` / `n8n_pruning_max_age` / `_max_count` / `_hard_delete_buffer` / `_hard_delete_interval` / `_soft_delete_interval` (pruning; the last three are omitted while null, so the chart's own `1`, `15` and `60` apply). The chart reads these top-level only; there is no `config.executions`. There is no concurrency key: chart 2.0 removed `executions.concurrency.productionLimit`, see `env.worker` above and `docs/operations.md` -> "How worker concurrency and scale-out interact". |
| `taskRunners.*` | Exposed: `enabled`, `mode` (always `external`), the sidecar `resources` (`n8n_task_runner_cpu_*` / `memory_*`), `launcher.autoShutdownTimeout` (`n8n_task_runner_auto_shutdown_timeout`), and the launcher config through `customConfig` (see `taskRunners.customConfig` below). Chart 2.0 removed `nativePythonRunner` and `broker.listenAddress`; the module sends neither (the runner image decides whether Python runs, and `n8n_task_runner_python_enabled` acts on the launcher config). `broker.port`, `launcher.logLevel` and `probes` are not exposed. |
| `taskRunners.authToken` | `existingSecret = "n8n-task-runner-token"`, `existingSecretKey = "N8N_RUNNERS_AUTH_TOKEN"`: the module generates the token (`random_password.task_runner_token`) and writes it to that Secret (`kubernetes_secret_v1.n8n_task_runner_token`), because chart 2.0 never generates one and no longer takes it as a value. Set only while task runners are enabled. |
| `taskRunners.customConfig` | Set to the module's own launcher config ConfigMap (`n8n-task-runners`, key `n8n-task-runners.json`, from `task_runners_config.tf`), which replaces the runner image's. It carries the allowlists (`n8n_js_*`, `n8n_python_*`) and `n8n_task_runner_max_concurrency`, and omits the Python runner when `n8n_task_runner_python_enabled = false`. |
| `taskRunners.image.repository`, `.tag` | Exposed as `n8n_task_runner_image_repository` and `n8n_task_runner_image_tag`. Each is omitted when null: the chart's `n8nio/runners` applies for the repository, and the tag falls back to the application image tag. `taskRunners.image.digest` is not exposed. |
| `taskRunners.resources` | Exposed as `n8n_task_runner_cpu_request` / `_cpu_limit` / `_memory_request` / `_memory_limit`. This is the only key the chart reads for the sidecar container: `_helpers.tpl`'s `n8n.taskRunnerContainer` helper renders it directly, and the top-level `resources` block has no `taskRunner` pool. |
| `resources.*` | Exposed for the three pools the chart defines here: main, worker, webhookProcessor. The task-runner sidecar is sized through `taskRunners.resources` above, not through this block. |
| `serviceAccount.create`, `.name` | Exposed: `create` is false (and the name the module's own) only while `n8n_image_pull_secrets` makes the module own the account. |
| `serviceAccount.annotations` | Not exposed. There is no cloud IAM binding on this platform. |
| `serviceAccount.automountServiceAccountToken`, `rbac` | Not set, chart defaults apply: no Kubernetes API token in the pods and no Role or RoleBinding (`rbac.create` is false), because n8n never calls the Kubernetes API. |
| `secretRefs.existingSecret` | Set by the module to `n8n-secrets` (its own Secret) or to the Secret named by `n8n_encryption_key_secret_ref`. Chart 2.0 reads only `N8N_ENCRYPTION_KEY` from it. `secretRefs.env` is not set: with `existingSecret` set the chart renders no Secret of its own. |
| `extraVolumes`, `extraVolumeMounts` | Exposed, for shared storage across the pools, plus one managed `ca-bundle` Secret volume and read-only `subPath` mount at `/etc/n8n-certs/ca-bundle.crt` appended when `n8n_extra_ca_pem` is set. |
| `podAnnotations` | Rendered when `n8n_extra_ca_pem` is set (a `checksum/extra-ca` annotation, so a changed PEM rolls the pods, since Node reads `NODE_EXTRA_CA_CERTS` once at start) or when `valkey_password_rotation_roll_enabled` is true on the valkey backend (a `checksum/valkey-password` annotation). |
| `extraContainers`, `extraInitContainers` | Exposed as `n8n_extra_containers` and `n8n_extra_init_containers`. Omitted entirely when empty. |
| `dnsConfig` | Exposed as `n8n_dns_config`. Omitted when null or empty. `dnsPolicy` and `hostAliases` are not exposed. |
| `s3.*` | **Never sent**: `s3.enabled` defaults to false in the chart and the module provisions no bucket (see the out-of-scope section in the README). S3 binary data storage needs an n8n Business or Enterprise licence, which this Community-only module does not carry. Binary data follows `n8n_binary_data_mode` (`database` by default, or `filesystem` on a shared volume you mount). |
| `license`, `multiMain` | **Never set, by design.** Both are licence-gated. The module deploys Community edition only and renders no licence key. |
| `N8N_LOG_STREAMING_*` | **Never set, by design**, and no input exists for it. n8n's log streaming (forwarding the event log to a webhook, syslog or Sentry) is licence-gated, so it would do nothing on the Community edition this module deploys. Upstream `n8n-io/terraform-aws-n8n` carries `n8n_log_streaming_managed_by_env` and `n8n_log_streaming_destinations`; both are dropped here for that reason and not by oversight. Pod logs themselves are unaffected and go to stdout as usual, so any cluster log shipper still collects them. |
| `persistence.*` | Not set, chart defaults apply (no PVC; the main pod's `/home/node/.n8n` is an `emptyDir`). Shared storage across the pools goes through `n8n_extra_volumes` instead. |

## Not currently configurable

These 25 chart keys get no typed input and are left at chart defaults:

`affinity`, `commonAnnotations`, `commonLabels`, `containerSecurityContext`,
`dnsPolicy`, `enableServiceLinks`, `envFrom`, `extraObjects`,
`fullnameOverride`, `hostAliases`, `httpRoute`, `imagePullSecrets`, `license`,
`multiMain`, `nameOverride`, `nodePlacement`, `nodeSelector`, `persistence`,
`podLabels`, `podSecurityContext`, `probes`, `rbac`, `s3`, `service`,
`tolerations`.

Three of those, `license`, `multiMain` and `s3`, are deliberate and permanent:
licence-gated or out of scope. The rest are simply not surfaced yet. If you need
one as a first-class input, open an issue saying which and what for, and it is a
small change; until then `n8n_extra_helm_values` reaches all of them.

## Custom images, community nodes and sidecars

Baking community nodes into your own image is a first-class path, and it takes
three inputs that work together:

```hcl
n8n_image_repository       = "ghcr.io/you/n8n-with-nodes"
n8n_image_tag              = "3.7.6-mynodes"
n8n_task_runner_image_tag  = "3.7.6"            # the n8n version underneath
n8n_custom_extensions_path = "/opt/n8n-nodes"    # where n8n scans, N8N_CUSTOM_EXTENSIONS
```

The module refuses the incoherent combinations at plan time rather than letting
you find them in a CrashLoopBackOff. A custom repository with no explicit tag is
rejected, because a custom repository almost never publishes one called
`stable`. A custom image with task runners on and no runner tag is rejected,
because the chart would otherwise resolve the runner tag from the application
tag, and `n8nio/runners` has never published `3.7.6-mynodes`. A
`n8n_custom_extensions_path` that no volume mount or custom image provides is
rejected too.

If you only need extra community nodes and not a custom image, n8n can install
them at runtime instead, which needs no image build at all. Set
`N8N_COMMUNITY_PACKAGES_ENABLED` through `n8n_extra_env`, and consider
`n8n_reinstall_missing_packages` so a rescheduled pod repairs its own node set.
That one raises the webhook processor's resource floor and the module enforces
the floor, because the default sizing is what failed when npm install ran inside
the pod.

**Sidecars are exposed**, as `n8n_extra_containers` and
`n8n_extra_init_containers`. A sidecar shares the pod's network namespace, so it
reaches n8n on `localhost:5678` with no service in between:

```hcl
n8n_extra_containers = [{
  name          = "log-shipper"
  image         = "ghcr.io/you/shipper:1.0.0"
  args          = ["--target", "loki:3100"]
  ports         = [{ name = "metrics", container_port = 9100 }]
  volume_mounts = [{ name = "logs", mount_path = "/var/log/n8n" }]
  resources     = { cpu_request = "50m", memory_limit = "128Mi" }
}]
```

Both are typed to the fields a sidecar actually uses rather than to the whole
Kubernetes container schema, the same trade `n8n_extra_volumes` makes by
exposing three volume sources out of a dozen. Probes, lifecycle hooks and
securityContext are not covered; a sidecar needing those still goes through
`n8n_extra_helm_values`. The module translates snake_case to Kubernetes
spelling (`container_port` to `containerPort`, `mount_path` to `mountPath`) and
renders only the resource corners you set, because a null request is rejected by
the API server where an absent one inherits the namespace default.

## Escape hatches

Unlike the AWS sibling, this module does have a generic raw-values passthrough,
so nothing in the chart is actually out of reach.

**`n8n_extra_env`** takes a typed list of name/value pairs and applies them to
every n8n pod, through chart 2.0's `env.shared` map. **`n8n_extra_env_from_secret`**
does the same for values that live in a Kubernetes Secret you own, as
`secretKeyRef` entries. Reserved names that would fight the module's own wiring,
or that chart 2.0 computes from its own values and rejects in an env map, are
refused at plan time.

**`n8n_extra_helm_values`** takes raw YAML and is merged on top of everything
the module renders, so it wins on conflict. Use it for any chart key without a
typed input, and for environment entries that neither env input can express, such
as a `configMapKeyRef` or `fieldRef` under `env.shared`. Helm merges maps, so an
overlay under `env.*` changes only the names it sets; it must not set the
retired `config.extraEnv`, which the module rejects at plan.

The trade is the usual one. Anything set through `n8n_extra_helm_values` is
invisible to the module's validation and to its tests, so a key you misspell
fails in the cluster rather than at plan time (chart 2.0's schema rejects it at
the Helm render, which is at apply). Prefer a typed input where one exists, and
open an issue when one should.
