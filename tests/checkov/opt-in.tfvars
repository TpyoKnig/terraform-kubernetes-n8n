# Variable values for the second checkov pass in tests/scripts/check-checkov.sh.
#
# checkov evaluates `count` from variable defaults and answers every check on
# a count-0 resource with UNKNOWN, which it omits from the report, so what the
# default scan sees of a toggle-gated resource depends on how checkov happens
# to resolve its count expression (see AGENTS.md, "Known gap" under Static
# analysis). This file turns the module root's default-off toggles on so the
# same checks reach those resources with the count resolved. Add a line here
# whenever you add an opt-in Kubernetes resource, and add its address to
# OPT_IN_RESOURCES in the script so the pass fails loudly if the scan stops
# reaching it.
#
# Not a terraform.tfvars: Terraform never reads this file, only checkov does,
# and only when the script passes it with --var-file. The values below are
# placeholders for a static scan; nothing here is ever planned or applied.
#
# Every count gate in the module root, and why it is or is not below:
#
#   Listed (the opt-in scan asserts this exact checkov address):
#     kubernetes_service_v1.n8n_main_metrics_lan   metrics_lan_expose.enabled
#     kubernetes_service_v1.cnpg_lan               cnpg_lan_expose.enabled
#     kubernetes_secret.n8n_ca_bundle              n8n_extra_ca_pem
#
#   Not listed because the default scan already reaches them or checkov cannot
#   distinguish the opt-in state:
#     kubernetes_service_account_v1.n8n (n8n_image_pull_secrets): checkov 3.4.7
#       reports it without an index with both the toggle omitted and enabled,
#       so its presence does not prove the opt-in path was evaluated.
#     kubernetes_secret.n8n_redis (redis_auth_token): setting it here makes
#       checkov 3.4.7 drop the resource from the report, the opposite of what
#       a toggle should do, so it stays at its default and is covered there.
#     kubernetes_config_map_v1.task_runners_config, kubernetes_secret_v1
#       .valkey_auth, kubernetes_job_v1.cnpg_ready,
#       kubernetes_ingress_v1.n8n_webhook_supplementary: on in the defaults.
#
#   Not listed because checkov 3.4.7 has no check for the type, so a toggle
#   would add nothing to the report: kubernetes_pod_disruption_budget_v1
#   (n8n_webhook_pdb_enabled, n8n_worker_pdb_enabled, both default on),
#   kubernetes_horizontal_pod_autoscaler_v2 (k8s_keda_installed with
#   n8n_webhook_hpa_enabled), kubernetes_namespace_v1 (create_namespace),
#   kubectl_manifest.cnpg_cluster and .cnpg_pooler (a CRD, not a Kubernetes
#   resource type checkov knows), module.cluster_capacity, random_id and
#   random_password. kubernetes_secret.n8n_secrets and n8n_db_secret are
#   gated on a caller-supplied secret reference or on
#   postgres_backend = "external", neither of which a toggle can turn on
#   without turning the other path off.
n8n_metrics_enabled    = true
metrics_lan_expose     = { enabled = true }
cnpg_lan_expose        = { enabled = true }
n8n_extra_ca_pem       = "checkov-placeholder"
n8n_image_pull_secrets = ["checkov-placeholder"]
