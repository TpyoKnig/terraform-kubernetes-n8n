# Infrastructure-only mode

`create_n8n_workload = false` makes the module provision what n8n needs before
it can run, and stop there. You install the n8n chart yourself, with Helm, Argo
CD or Flux, from values the module renders for you. The default (`true`) plans
exactly as before.

This is the counterpart of `create_kubernetes_resources` in
[terraform-aws-n8n](https://github.com/n8n-io/terraform-aws-n8n)
([#217](https://github.com/n8n-io/terraform-aws-n8n/pull/217),
[#233](https://github.com/n8n-io/terraform-aws-n8n/pull/233)). The flag is
named differently because every resource in this module is a Kubernetes
resource, so "no Kubernetes resources" would describe nothing. The boundary is
different too: see [Differences from the AWS module](#differences-from-the-aws-module).

Use it for a new deployment. Setting it to `false` on a running deployment
**uninstalls n8n** (the Helm release is destroyed) and leaves the backing
services and Secrets in place.

## What the module still creates

| Object | Condition |
|---|---|
| Namespace | `create_namespace = true` (the default) |
| CloudNativePG `Cluster` and its readiness Job | `postgres_backend = "cnpg"` (the default) |
| Optional CNPG `Pooler` | `postgres_backend = "cnpg"` and `cnpg_pooler_enabled = true` |
| Optional CNPG LAN Service | `postgres_backend = "cnpg"` and `cnpg_lan_expose.enabled = true` |
| Valkey release and its auth Secret | `redis_backend = "valkey"` (the default) |
| Secret `n8n-secrets` (the encryption key) | `n8n_encryption_key_secret_ref` is unset; the module writes this Secret using `n8n_encryption_key` or a generated key |
| Secret `n8n-task-runner-token` | `n8n_task_runners_enabled = true` (the default) |
| Secret `n8n-ca-bundle-secret` | `n8n_extra_ca_pem` is set |

## What it does not create

| Object | What to do instead |
|---|---|
| The n8n Helm release, and with it the chart's Ingress, worker `ScaledObject`, CPU HPA and Deployments | Install the chart (below) |
| Supplementary webhook `Ingress` for `/webhook-waiting-slack` and `/webhook-waiting-telegram` | With `create_ingress = true` the chart's own Ingress, in the values, does not route these two paths. Add an Ingress for them yourself: same host and class, backend `n8n_webhook_service_name` on `n8n_service_port` |
| Webhook-processor `HorizontalPodAutoscaler` (KEDA path) | The values switch the chart's own webhook HPA off while `k8s_keda_installed` is true, so bring your own autoscaling for `n8n-webhook-processor`, or set `k8s_keda_installed = false` |
| `PodDisruptionBudget`s for the webhook processors and workers | Create them if you want them (`maxUnavailable: 1`, selecting `app.kubernetes.io/component` `webhook-processor` and `worker`, `app.kubernetes.io/instance: n8n`) |
| ConfigMaps: task-runner launcher config, binary data mode | Create them from the `n8n_config_maps` output |
| ServiceAccount `n8n-pull` (only with `n8n_image_pull_secrets`) | Create it from the `n8n_service_account` output |
| The metrics LAN `Service` (`metrics_lan_expose`) | Create it yourself; the module warns when the input is set |
| Passwords on an external backend (`n8n-db-secret`, `n8n-redis-secret`) | Create the Secret and name it with `db_password_secret_ref` / `redis_auth_token_secret_ref` |

## Inputs that behave differently

- `db_password` and `redis_auth_token` are rejected (the plan fails) when
  `create_n8n_workload = false` **and** the backend is `"external"`
  ([#233](https://github.com/n8n-io/terraform-aws-n8n/pull/233)). The module
  would write the literal into state and into a Secret for a workload it does
  not deploy. Use `db_password_secret_ref` and `redis_auth_token_secret_ref`.
  On the `cnpg` and `valkey` backends both inputs are ignored, as always, and
  stay accepted. Pods read an AUTH token at start, so restart them after
  rotating the Secret.
- An n8n 2.x image tag fails the plan through a precondition on the
  `n8n_helm_values` output, because the precondition on the release has no
  instance in this mode.
- `create_ingress`, `k8s_ingress_*`, `n8n_extra_helm_values` and every other
  n8n-level input still shape the values. Only objects the module creates
  itself are skipped.

## Outputs

| Output | Use |
|---|---|
| `n8n_helm_values` (sensitive) | The values the module's own release would receive: a list of YAML documents, applied in order. The first is the module's, the second (if present) is `n8n_extra_helm_values` |
| `n8n_chart_repository`, `n8n_chart_version` | Where and which chart to install |
| `n8n_config_maps` | Name and data of each ConfigMap to create |
| `n8n_service_account` | The account and pull secrets to create when `n8n_image_pull_secrets` is non-empty, else `null` |
| `namespace`, `backing_services`, `n8n_service_name`, `n8n_webhook_service_name`, `n8n_service_port`, `n8n_webhook_path_prefixes`, `n8n_url` | Unchanged; the same names the values use |
| `n8n_encryption_key` (sensitive) | When the module owns the key, back up the Secret it writes; when `n8n_encryption_key_secret_ref` is set, back up that caller-owned Secret |

## Installing n8n

The outputs belong to the module. Re-export what you read from your own root
module, because `terraform output` shows only the root's outputs:

```hcl
output "n8n_helm_values" {
  value     = module.n8n.n8n_helm_values
  sensitive = true
}
output "n8n_chart_repository" { value = module.n8n.n8n_chart_repository }
output "n8n_chart_version" { value = module.n8n.n8n_chart_version }
output "n8n_config_maps" { value = module.n8n.n8n_config_maps }
output "n8n_service_account" { value = module.n8n.n8n_service_account }
output "namespace" { value = module.n8n.namespace }
```

The release name must be `n8n` and the namespace the `namespace` output: the
Service, Secret and ConfigMap names in the values and in the other outputs
assume both.

```bash
NS=$(terraform output -raw namespace)

# ConfigMaps from the module (an empty map creates nothing).
CONFIG_MAPS=$(terraform output -json n8n_config_maps)
if [ "$(printf '%s' "$CONFIG_MAPS" | jq 'length')" -gt 0 ]; then
  printf '%s' "$CONFIG_MAPS" | jq --arg ns "$NS" '{
    apiVersion: "v1", kind: "List",
    items: (to_entries | map({apiVersion: "v1", kind: "ConfigMap",
                              metadata: {name: .key, namespace: $ns}, data: .value}))
  }' | kubectl apply -f -
fi

VALUES=$(mktemp)            # mktemp creates a file only you can read
terraform output -json n8n_helm_values | jq -r '.[0]' > "$VALUES"

SERVICE_ACCOUNT=$(terraform output -json n8n_service_account)
if [ "$SERVICE_ACCOUNT" != "null" ]; then
  printf '%s' "$SERVICE_ACCOUNT" | jq --arg ns "$NS" '
    {apiVersion: "v1", kind: "ServiceAccount",
     metadata: {name: .name, namespace: $ns},
     imagePullSecrets: [.image_pull_secrets[] | {name: .}]}
  ' | kubectl apply -f -
fi

helm upgrade --install n8n \
  "$(terraform output -raw n8n_chart_repository)/n8n" \
  --version "$(terraform output -raw n8n_chart_version)" \
  -n "$NS" --values "$VALUES" --wait
rm -f "$VALUES"
```

For an `https://` chart repository use `--repo <repository> n8n` instead of the
`oci://` reference (replace the chart argument above with `n8n --repo <repository>`).
The module-owned `n8n_config_maps` and `n8n_service_account` outputs assume the
module's names in the rendered values; the input validation rejects overlays
that change those managed references. If `n8n_extra_helm_values` is set, write
`terraform output -json n8n_helm_values | jq -r '.[1]'` to a second file and
pass it as a second `--values`, after the first.

With the in-cluster CNPG and Valkey backends, the module waits for Postgres to
answer before the apply finishes, so Postgres and the queue are ready by the
time you install. With external backends, readiness is caller-owned.

## Differences from the AWS module

| | terraform-aws-n8n `create_kubernetes_resources = false` | This module `create_n8n_workload = false` |
|---|---|---|
| Kubernetes API | Never called | Called, for the backing services and Secrets |
| Namespace, Secrets | Not created; the operator creates them | Created (the namespace follows `create_namespace`) |
| Encryption key | Not generated; `n8n_encryption_key` is rejected | Generated into `n8n-secrets` as usual |
| Backing services | AWS (RDS, ElastiCache) | CNPG and Valkey in the cluster |
| Literal `db_password` / `redis_auth_token` | Rejected on external paths | Rejected on external paths, same reason: no module-written Secret |
| `n8n_helm_values` | One YAML string | A list of YAML documents, because this module's release takes `n8n_extra_helm_values` as a second values document |
| Example | `examples/infrastructure-only` | None; `examples/homelab` with the flag set is the same shape |

The AWS module skips every Kubernetes object because its Terraform runs where
it cannot reach the cluster API. On this module's default, module-managed path,
the cluster API is reachable and the backing services are Kubernetes objects,
so the cut falls between the platform the application needs and the application itself.

## Destroying

`terraform destroy` removes the backing services and the Secrets. Uninstall
n8n first (`helm uninstall n8n -n <namespace>`), and remove anything you
created in the namespace. A module-created namespace takes every object in
it, including Secrets you created and named through `*_secret_ref`, so back up
the encryption key (`n8n_encryption_key`) before you destroy.
