# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

# ── Routing ───────────────────────────────────────────────────────────────────
# The module renders an Ingress only when create_ingress = true. Everything
# below is what a caller needs to route to the workload themselves when it is
# false; see examples/homelab-split-ingress for a worked version.

output "n8n_service_name" {
  description = "Name of the Kubernetes Service fronting the n8n main pods (the editor UI and REST API), on port 5678. Point a caller-owned Ingress at this when create_ingress = false."
  value       = local.n8n_service_name
}

output "n8n_webhook_service_name" {
  description = "Name of the Kubernetes Service fronting the n8n webhook processors, on port 5678. Production webhooks are disabled on the main pods, so a caller-owned Ingress must route the webhook prefixes here."
  value       = local.n8n_webhook_service_name
}

output "n8n_webhook_path_prefixes" {
  description = "Path prefixes that must be routed to n8n_webhook_service_name rather than n8n_service_name. The main pods run with production webhooks disabled, so requests to any of these that reach them get no webhook handler and fall through to the editor HTML (200), not a webhook response: /webhook, /webhook-waiting, /form, /form-waiting, /mcp, and the Slack and Telegram human-in-the-loop callbacks /webhook-waiting-slack and /webhook-waiting-telegram (sibling paths, so a /webhook-waiting Prefix rule does not cover them). Route all of them when building your own Ingress with create_ingress = false."
  value       = local.n8n_webhook_path_prefixes
}

output "n8n_service_port" {
  description = "Port both n8n Services listen on. Use with n8n_service_name / n8n_webhook_service_name when building your own Ingress."
  value       = local.n8n_service_port
}

output "n8n_url" {
  description = "URL n8n is served at. The module creates no DNS record for it: publishing the hostname is caller-owned on this platform, because how a name reaches a self-hosted cluster depends entirely on the setup (a tunnel, a public LoadBalancer, split-horizon DNS, a reverse proxy)."
  value       = "https://${local.n8n_domain}"
}

output "n8n_webhook_url" {
  description = "Base URL n8n advertises in every production webhook, form and MCP URL it generates (WEBHOOK_URL). Set by n8n_webhook_url when given, which is the split-hostname topology: editor on one name, webhooks on another. Otherwise it follows the hostname the Ingress routes, k8s_ingress_host when set and n8n_domain when not, because that is the name callers can actually reach. On that fallback path it equals n8n_url, unless k8s_ingress_host names something other than n8n_domain, in which case n8n_url reports N8N_HOST and this reports the routed name. With n8n_webhook_url given the two differ by design, which is the whole point of setting it. Worth asserting on in a caller's own test suite, because getting it wrong fails silently. n8n keeps working, the editor keeps working, and only the external system POSTing to a stale address finds out."
  # The local the chart's webhook.url is set from (k8s_values_webhook in
  # locals.tf), so this output is the address n8n advertises on every topology.
  value = local.k8s_webhook_url
}

output "n8n_oauth_callback_url" {
  description = "Redirect URI to register with any OAuth2 provider a credential will use (Slack, Google, Microsoft and the rest). n8n builds this from N8N_EDITOR_BASE_URL, which is the editor hostname, not the webhook one: on a split ingress the two differ, and the webhook host routes only the /rest/projects prefix that n8n's Agents chat integrations require, so this callback path matches no rule there and the ingress 404s it before it reaches a pod. Exposed because that is not guessable from the other outputs and getting it wrong fails in the provider's UI, at the end of a consent flow, with no n8n log line to find. The /rest segment is n8n's default and stays that way: N8N_ENDPOINT_REST is reserved by the module, so this cannot drift from what the workload serves."
  value       = "${local.k8s_editor_base_url}/rest/oauth2-credential/callback"
}

output "ingress_proxy_body_size" {
  description = "The nginx proxy-body-size value the module derives from n8n_payload_size_max (the payload ceiling plus 2 MiB of multipart-framing headroom, as an \"NNm\" string), or the literal \"32m\" while n8n_payload_size_max is left at its null default. For callers running create_ingress = false: put this in your own Ingress's nginx.ingress.kubernetes.io/proxy-body-size annotation instead of a literal, so your proxy's limit and n8n's limit cannot disagree."
  value       = local.ingress_proxy_body_size
}

output "namespace" {
  description = "Kubernetes namespace n8n is deployed into."
  # Deliberately sourced from local.namespace_name rather than var.k8s_namespace
  # directly. On the create_namespace = true path (the default), that local
  # reads the resource attribute rather than the plan-time-constant variable,
  # so a caller's own kubernetes_* resources referencing this output get a
  # dependency edge on the namespace; without it Terraform schedules them
  # concurrently and they fail with `namespaces "n8n" not found`. That trap is
  # easy to hit on the create_ingress = false path, where the caller's
  # Ingresses are the first thing to reference this output. On the
  # create_namespace = false path there is no module-owned namespace resource
  # to depend on, so the local is just var.k8s_namespace, and there is nothing for
  # a consumer to wait on: the namespace already existed before this apply.
  value = local.namespace_name
}

# ── Secrets ───────────────────────────────────────────────────────────────────
# Retrieve with terraform output -raw <name>

output "n8n_encryption_key" {
  description = "n8n encryption key. Back this up in a password manager: losing it makes every stored credential unreadable, and that survives a database restore: restoring Postgres into a new deployment without this key leaves the credentials there but undecryptable. It is also the value to pass as var.n8n_encryption_key when rebuilding a deployment against existing data. Null when n8n_encryption_key_secret_ref is set: the key then lives in a Secret the module never reads, so backing it up belongs to that Secret's owner."
  value       = local.n8n_encryption_key
  sensitive   = true
}

# ── Backing services ──────────────────────────────────────────────────────────

output "backing_services" {
  description = "Resolved endpoints for n8n's Postgres and Redis backends. Names the in-cluster CNPG rw Service and Valkey Service on the default path, or the caller-supplied endpoints when postgres_backend / redis_backend are \"external\". With cnpg_pooler_enabled, postgres_host is the PgBouncer Service rather than the rw Service, because that is what n8n connects to; postgres_direct_host stays pointed at Postgres itself for the maintenance that a transaction-mode pooler cannot carry (session advisory locks, LISTEN/NOTIFY, an interactive psql holding session state). The secret names are where each password actually lives; the module never emits those values as outputs, because on the in-cluster path it does not own them: CNPG generates the Postgres password into its own `<cluster>-app` Secret. Useful for a Grafana datasource, a debug pod, or a smoke test that needs to reach the backing services directly."
  value = {
    # Consumed by tests/scripts/smoke-test.sh.
    postgres_host   = local.k8s_pg_host
    postgres_secret = local.k8s_pg_secret_name

    # What n8n uses is postgres_host above, which becomes the pooler when one
    # is enabled. This is always Postgres itself, so a debug pod or a migration
    # that needs session scope has somewhere to go that is not behind
    # PgBouncer. Null on the external path, where the module knows only the one
    # endpoint the caller gave it.
    postgres_direct_host = local.cnpg_enabled ? local.cnpg_service_host : null
    redis_host           = local.k8s_redis_host
    redis_secret         = local.k8s_redis_secret_name
    # The module is the only writer of N8N_DEFAULT_BINARY_DATA_MODE, both names
    # being reserved against n8n_extra_env and n8n_extra_env_from_secret, so
    # the input is what the pods run and this output cannot drift from it.
    binary_storage = var.n8n_binary_data_mode
  }
}

# ── Infrastructure-only mode ──────────────────────────────────────────────────
# Meant for create_n8n_workload = false, where a caller installs the chart
# themselves. Populated in both modes.

output "n8n_helm_values" {
  description = "The Helm values the module passes to its own n8n release, one YAML document per list element, to be applied in order (later elements override earlier ones): the module's values, then n8n_extra_helm_values when set. Meant for infrastructure-only mode (create_n8n_workload = false), where you install the chart: terraform output -json n8n_helm_values | jq -r '.[0]' | helm upgrade --install n8n CHART --version VERSION -n NAMESPACE --values - (and the same for .[1] as a further --values file, if present, via a file you write with mktemp), where CHART is the n8n_chart_repository output followed by /n8n, VERSION is n8n_chart_version and NAMESPACE the namespace output. The release name must be n8n and the namespace the namespace output: Service, Secret and ConfigMap names in the values and in the other outputs assume both. The values carry only references to Secrets, never credentials, but n8n_extra_env literals and the rest of your inputs do appear, so the output is sensitive."
  value       = local.n8n_helm_values
  sensitive   = true

  # helm_release.n8n carries this rule on the default path. With
  # create_n8n_workload = false the release has no instance and its
  # precondition never runs, so the output owns it there. Applied in that mode
  # only, so each path has one owner for the error.
  precondition {
    condition     = var.create_n8n_workload ? true : local.n8n_image_rule_ok
    error_message = local.n8n_image_needs_n8n_3_error
  }
}

output "n8n_chart_repository" {
  description = "Repository of the n8n Helm chart: the n8n_chart_repository input, which the module's own release installs from. An oci:// value is installed as the repository followed by /n8n; an https:// value as chart n8n with --repo set to the repository. In infrastructure-only mode, install from here at n8n_chart_version with n8n_helm_values."
  value       = var.n8n_chart_repository
}

output "n8n_chart_version" {
  description = "Version of the n8n Helm chart: the n8n_chart_version input, which the module's own release installs. n8n_helm_values is written for exactly this version."
  value       = var.n8n_chart_version
}

output "n8n_config_maps" {
  description = "ConfigMaps the n8n release mounts or references, as a map of name to data: the task runner launcher config (when n8n_task_runners_enabled) and the binary data mode (when n8n_binary_data_mode = \"filesystem\"). The module creates them itself on the default path. With create_n8n_workload = false it creates none, and you must create each in the namespace output before installing the chart, with exactly this data: for example terraform output -json n8n_config_maps | jq -c 'to_entries[]' and one kubectl create configmap per entry. Empty when neither is in use."
  value = merge(
    var.n8n_task_runners_enabled ? { "${local.cnpg_release_name}-task-runners" = local.task_runners_config_data } : {},
    var.n8n_binary_data_mode == "filesystem" ? { (local.n8n_binary_data_config_map_name) = local.n8n_binary_data_config_data } : {},
  )
}

output "n8n_service_account" {
  description = "The ServiceAccount the n8n release runs as when n8n_image_pull_secrets is set: its name and the pull Secrets it must carry. Null when n8n_image_pull_secrets is empty, where the chart creates its own account. The module creates the account on the default path; with create_n8n_workload = false it does not, and the values name it with serviceAccount.create = false, so you create it first."
  value       = local.n8n_manages_service_account ? { name = local.n8n_service_account_name, image_pull_secrets = var.n8n_image_pull_secrets } : null
}
