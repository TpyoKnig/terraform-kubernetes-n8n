# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

# Contract tests for the module's public inputs and the values tree it renders.
#
# Every provider is mocked, so these run with no cluster and no credentials:
# the point is to assert what the module *plans*, which is where the module's
# own logic lives. Behaviour that only shows up against a live API belongs in
# tests/scripts/smoke-test.sh instead.
#
# Run: terraform test
#   (from the module root - requires terraform >= 1.11)

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  n8n_domain = "n8n.test.example.com"

  # cnpg is the default backend and no backup is the default state, so
  # check.cnpg_has_no_backup_configured fires on every run that has not
  # configured one. Acknowledged once here; the runs that are about the check
  # itself override it.
  cnpg_backup_acknowledged = true
}

run "postgres_backend_defaults_to_cnpg" {
  command = plan

  assert {
    condition     = var.postgres_backend == "cnpg"
    error_message = "postgres_backend must default to \"cnpg\", the in-cluster Postgres."
  }
}

run "redis_backend_defaults_to_valkey" {
  command = plan

  assert {
    condition     = var.redis_backend == "valkey"
    error_message = "redis_backend must default to \"valkey\", the in-cluster queue."
  }
}

# ── Enum validation rejects unknown values ────────────────────────────────────

run "postgres_backend_rejects_unknown_value" {
  command = plan

  variables {
    postgres_backend = "aurora"
  }

  expect_failures = [var.postgres_backend]
}

run "redis_backend_rejects_unknown_value" {
  command = plan

  variables {
    redis_backend = "memorystore"
  }

  expect_failures = [var.redis_backend]
}

# The module provisions no bucket and renders s3.enabled = false, so accepting
# "s3" here would emit N8N_EXECUTION_DATA_STORAGE_MODE=s3 against object storage
# that was never configured, and every pod would refuse to start. Rejected at
# plan time instead of discovered in a crash loop.
run "execution_data_storage_mode_rejects_object_storage" {
  command = plan

  variables {
    n8n_execution_data_storage_mode = "s3"
  }

  expect_failures = [var.n8n_execution_data_storage_mode]
}

# ── Queue-depth worker autoscaling ───────────────────────────────────────────

run "keda_off_by_default_leaves_the_chart_cpu_hpa" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"
    create_ingress   = false
  }

  assert {
    condition     = local.k8s_values_hpa.hpa.worker.enabled == true
    error_message = "With k8s_keda_installed = false the chart's CPU worker HPA must stay enabled - it is the only thing scaling workers on that path."
  }

  assert {
    condition     = length(keys(local.k8s_values_keda)) == 0
    error_message = "No KEDA values may be rendered unless the caller attests the operator is installed."
  }
}

run "keda_attestation_swaps_cpu_hpa_for_queue_depth" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"
    create_ingress   = false

    k8s_keda_installed               = true
    n8n_worker_keda_min_replicas     = 1
    n8n_worker_keda_max_replicas     = 12
    n8n_worker_keda_jobs_per_replica = 7
  }

  # The property that matters: exactly one controller owns the worker
  # Deployment. Both-on is the failure this pair of assertions exists to
  # prevent, and it cannot be caught by asserting either one alone.
  assert {
    condition     = local.k8s_values_hpa.hpa.worker.enabled == false
    error_message = "The chart's CPU worker HPA must be disabled when KEDA scales workers, or two controllers fight over the worker Deployment's replica count."
  }

  assert {
    condition     = local.k8s_values_keda.keda.enabled == true
    error_message = "k8s_keda_installed = true must render the chart's KEDA values."
  }

  assert {
    condition = (
      local.k8s_values_keda.keda.worker.minReplicaCount == 1 &&
      local.k8s_values_keda.keda.worker.maxReplicaCount == 12
    )
    error_message = "The ScaledObject must be bounded by the same n8n_worker_keda_* inputs the CPU HPA used, so a config tuned against one does not need retyping for the other."
  }

  assert {
    condition     = length(local.k8s_values_keda.keda.worker.triggers) == 2
    error_message = "Two triggers are required: bull:jobs:wait for queued work and bull:jobs:active for jobs held by a worker awaiting a task runner."
  }

  # The scaling client must read the same endpoint the workload does. Drift
  # between them scales against a queue nobody is filling.
  assert {
    condition     = alltrue([for t in local.k8s_values_keda.keda.worker.triggers : startswith(t.metadata.address, local.k8s_redis_host)])
    error_message = "KEDA triggers must address the same Redis endpoint the n8n workload uses."
  }

  # The AUTH token must reach KEDA by env reference, never as a literal in the
  # ScaledObject manifest.
  assert {
    condition     = alltrue([for t in local.k8s_values_keda.keda.worker.triggers : t.metadata.passwordFromEnv == "QUEUE_BULL_REDIS_PASSWORD"])
    error_message = "KEDA must resolve the Redis password from the worker pod's environment, not carry it in the ScaledObject."
  }

  # No TriggerAuthentication object exists to name: passwordFromEnv above
  # resolves the token from the worker container directly. An
  # authenticationRef = { name = "" } key used to be rendered regardless.
  assert {
    condition     = alltrue([for t in local.k8s_values_keda.keda.worker.triggers : !contains(keys(t), "authenticationRef")])
    error_message = "A KEDA trigger must not carry an authenticationRef naming a TriggerAuthentication object that cannot exist."
  }
}

run "webhook_autoscaling_is_owned_by_the_chart" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"
    create_ingress   = false

  }

  assert {
    condition     = local.k8s_values_hpa.hpa.webhookProcessor.enabled == true
    error_message = "The chart's webhookProcessor HPA must still be enabled - the module-managed one being absent should not mean no webhook autoscaling."
  }
}

# ── Multi-domain Ingress ──────────────────────────────────────────────────────
# n8n_domain alone renders one host; every name in n8n_additional_domains has to
# reach both the Ingress rules and the TLS block, or the certificate ends up
# covering names the Ingress does not serve.

run "kubernetes_ingress_serves_one_host_by_default" {
  command = plan

  variables {
    postgres_backend           = "cnpg"
    redis_backend              = "valkey"
    create_ingress             = true
    k8s_ingress_cluster_issuer = "letsencrypt-prod"
  }

  assert {
    condition     = local.k8s_ingress_hosts == tolist(["n8n.test.example.com"])
    error_message = "With no additional domains the host list must be exactly the canonical hostname."
  }

  assert {
    condition     = length(local.k8s_values_ingress.ingress.tls) == 1
    error_message = "One TLS block covering every host, so cert-manager issues a single Certificate."
  }
  # The third assertion this run used to carry here, that
  # modules/cluster-capacity actually instantiates on this path, now lives in
  # tests/opentofu-gaps/cluster-capacity-module-instantiation-gap.tftest.hcl:
  # OpenTofu v1.13.2's test runner cannot resolve length(module.x) for a
  # count-conditioned module with zero output blocks (see that file's header).
}

# The node read is an ordinary data source, so a plan somewhere the cluster is
# unreachable fails on it. This is the way out, and it has to actually remove
# the read rather than only silencing the warning.
run "the_capacity_check_can_be_turned_off" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"
    create_ingress   = false

    k8s_capacity_check_enabled = false
  }

  assert {
    condition     = length(module.cluster_capacity) == 0
    error_message = "k8s_capacity_check_enabled = false must remove the submodule, and with it the node read - not just suppress the warning."
  }
}

run "kubernetes_ingress_serves_every_configured_domain" {
  command = plan

  variables {
    postgres_backend           = "cnpg"
    redis_backend              = "valkey"
    create_ingress             = true
    k8s_ingress_cluster_issuer = "letsencrypt-prod"

    # Mixed case on purpose: Kubernetes rejects an uppercase Ingress host, so
    # the module has to normalize rather than pass the caller's string through.
    n8n_additional_domains = ["Hooks.Test.Example.com", "alt.test.example.com"]
  }

  assert {
    condition     = local.k8s_ingress_hosts == tolist(["n8n.test.example.com", "hooks.test.example.com", "alt.test.example.com"])
    error_message = "Every configured domain must be routed, lowercased, with the canonical hostname first."
  }

  assert {
    condition     = length(local.k8s_values_ingress.ingress.hosts) == 3
    error_message = "The chart's main Ingress must carry a rule per host."
  }

  assert {
    condition     = alltrue([for h in local.k8s_values_ingress.ingress.hosts : h.paths == [{ path = "/", pathType = "Prefix" }]])
    error_message = "Every host serves the editor and API at / on the main Ingress; the chart's webhook Ingress claims the webhook prefixes ahead of it."
  }

  # One certificate, every name. Two TLS blocks would mean two Certificates
  # racing for the same Ingress.
  assert {
    condition     = length(local.k8s_values_ingress.ingress.tls) == 1
    error_message = "TLS must stay a single secret covering every host."
  }

  assert {
    condition     = local.k8s_values_ingress.ingress.tls[0].hosts == local.k8s_ingress_hosts
    error_message = "The TLS block must name every routed host, or cert-manager issues a certificate that does not cover them all."
  }

  # The chart's webhook Ingress ranges over ingress.hosts, so the additional
  # names are routed to the webhook processors as well as the mains without a
  # second host list.
  assert {
    condition     = local.k8s_values_ingress.ingress.webhook.tls[0].hosts == local.k8s_ingress_hosts
    error_message = "The webhook Ingress must carry the same TLS host list as the main one."
  }

  # Chart 2.0 renamed ingress.webhookProcessor to ingress.webhook and gave it no
  # `enabled` of its own: the module sends className, annotations and tls, and
  # the chart hardcodes the five webhook path prefixes itself. Passing hosts or
  # paths looks like configuration and is silently discarded, which is how only
  # /webhook ended up routed while the block appeared to name it. The exact key
  # set is asserted so no retired key creeps back.
  assert {
    condition     = sort(keys(local.k8s_values_ingress.ingress.webhook)) == tolist(["annotations", "className", "tls"])
    error_message = "The ingress.webhook block must carry exactly className, annotations and tls: the chart ignores hosts and paths for it, and chart 2.0 has no enabled key there."
  }
}

# N8N_WEBHOOK_URL once sat in kubernetes_secret.n8n, which the chart never read
# it from, so n8n built webhook URLs from N8N_PROTOCOL + N8N_HOST - and
# N8N_PROTOCOL is "http", because TLS terminates at the ingress. Every
# advertised URL was http:// for an https:// endpoint, and n8n_webhook_url
# did nothing at all. Chart 2.0 reads neither name any more: webhook.url and
# editor.url are the only doors, and the module always sets both.
run "webhook_url_reaches_the_pods_on_the_kubernetes_backend" {
  command = plan

  variables {
    postgres_backend           = "cnpg"
    redis_backend              = "valkey"
    create_ingress             = true
    k8s_ingress_cluster_issuer = "letsencrypt-prod"
  }

  assert {
    condition     = local.k8s_values_webhook.webhook.url == "https://n8n.test.example.com"
    error_message = "With no override, N8N_WEBHOOK_URL must be https:// against the canonical ingress host."
  }

  # On a single host the callback follows the same name as everything else.
  # Asserted here too so the output is covered on the path where the chart,
  # not the module, renders N8N_EDITOR_BASE_URL.
  assert {
    condition     = output.n8n_oauth_callback_url == "https://n8n.test.example.com/rest/oauth2-credential/callback"
    error_message = "On a single host the OAuth callback URL must follow the ingress host; got ${output.n8n_oauth_callback_url}."
  }

  assert {
    condition     = local.k8s_values_editor.editor.url == "https://n8n.test.example.com"
    error_message = "editor.url must always be set, or n8n has no editor base URL to build the OAuth redirect from: chart 2.0 no longer reads N8N_HOST or N8N_PROTOCOL."
  }

  # Through the chart's typed keys, never as an env entry: the chart computes
  # N8N_WEBHOOK_URL and N8N_EDITOR_BASE_URL from webhook.url and editor.url, and
  # fails the render when an env map names either.
  assert {
    condition = nonsensitive(!anytrue([
      for name in ["N8N_WEBHOOK_URL", "N8N_EDITOR_BASE_URL"] :
      contains(keys(local.n8n_env_shared), name) || contains(keys(local.n8n_env_worker), name) || contains(keys(local.n8n_env_task_runner), name)
    ]))
    error_message = "N8N_WEBHOOK_URL and N8N_EDITOR_BASE_URL must not appear in any env map: chart 2.0 fails the render on the duplicate."
  }
}

# The wiring this asserts was documented long before it existed: the variable
# description promised secretRefs.existingSecret would follow the caller's
# Secret, while locals.tf hardcoded "n8n-secrets". With the module Secret
# count-gated to zero on this path, the chart was pointed at a Secret nothing
# created, and every pod sat in CreateContainerConfigError while the Secret
# the caller wrote was never read, unless it was itself named "n8n-secrets"
# and the hardcoded string happened to resolve to it.
run "the_encryption_key_secret_ref_reaches_the_chart" {
  command = plan

  variables {
    n8n_encryption_key_secret_ref = { name = "caller-n8n-secrets" }
  }

  assert {
    condition     = local.k8s_values_secret_refs.secretRefs.existingSecret == "caller-n8n-secrets"
    error_message = "secretRefs.existingSecret must name the caller's Secret when n8n_encryption_key_secret_ref is set; got ${local.k8s_values_secret_refs.secretRefs.existingSecret}."
  }

  assert {
    condition     = length(kubernetes_secret.n8n) == 0
    error_message = "The module Secret must not be created when the caller supplies their own: the chart reads N8N_ENCRYPTION_KEY from one Secret, and two Secrets means one of them is dead."
  }

  assert {
    condition     = length(random_id.n8n_encryption_key) == 0
    error_message = "No encryption key may be generated when the caller's Secret carries it: a module-held value that differs from the served one is worse than none."
  }
}

# The default path, pinned so the conditional above cannot drift: with no ref,
# the chart reads the module-owned Secret and that Secret exists.
run "the_default_path_serves_the_module_secret" {
  command = plan

  assert {
    condition     = local.k8s_values_secret_refs.secretRefs.existingSecret == "n8n-secrets"
    error_message = "With no n8n_encryption_key_secret_ref, secretRefs.existingSecret must stay on the module-owned Secret; got ${local.k8s_values_secret_refs.secretRefs.existingSecret}."
  }

  assert {
    condition     = length(kubernetes_secret.n8n) == 1
    error_message = "The module Secret must exist on the default path: it is the Secret the chart is pointed at."
  }
}

# The chart hardcodes the key name it reads on this path, so any other key is
# rejected at plan rather than accepted and ignored.
run "the_encryption_key_secret_ref_rejects_a_renamed_key" {
  command = plan

  variables {
    n8n_encryption_key_secret_ref = { name = "caller-n8n-secrets", key = "ENCRYPTION_KEY" }
  }

  expect_failures = [var.n8n_encryption_key_secret_ref]
}

run "webhook_url_can_name_a_different_host_than_the_editor" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"
    create_ingress   = false

    # The split-ingress topology: the editor lives on n8n_domain, webhooks are
    # advertised somewhere else entirely. Without this the input was accepted
    # and discarded, which breaks that topology silently.
    n8n_webhook_url = "https://hooks.test.example.com"
  }

  # Both URL values are always set, one apiece, which is what keeps the OAuth
  # redirect URI on the editor host on a split ingress: a split ingress routes
  # only the webhook prefixes to the webhook host, and the webhook processor
  # serves no /rest routes even when reached. Chart 1.x needed webhook.url
  # emptied, and both URLs carried back through extraEnv, to get there; chart 2.0
  # takes editor.url as a key of its own, so nothing is emptied.
  assert {
    condition     = local.k8s_values_webhook.webhook.url == "https://hooks.test.example.com"
    error_message = "webhook.url must carry the advertised webhook host on a split ingress."
  }

  # The regression this whole path exists for.
  assert {
    condition     = local.k8s_values_editor.editor.url == "https://n8n.test.example.com"
    error_message = "editor.url must name the editor host, not the webhook host."
  }

  assert {
    condition     = nonsensitive(!anytrue([for name in ["N8N_WEBHOOK_URL", "N8N_EDITOR_BASE_URL"] : contains(keys(local.n8n_env_shared), name)]))
    error_message = "A split ingress must not carry either URL through env.shared: chart 2.0 renders both from webhook.url and editor.url and fails on the duplicate."
  }

  # Asserted on the output as well as the local, because the split-hostname
  # examples assert against the output and a correct local wired to the wrong
  # output would leave them passing while the module reported the editor
  # address as the webhook one.
  assert {
    condition     = output.n8n_webhook_url == "https://hooks.test.example.com"
    error_message = "n8n_webhook_url output must carry the advertised webhook base URL; got ${output.n8n_webhook_url}."
  }

  assert {
    condition     = output.n8n_webhook_url != output.n8n_url
    error_message = "With n8n_webhook_url set to a different host, the two URL outputs must differ."
  }

  # The output exists so a caller can register the right redirect URI without
  # deriving it. Asserted against the webhook host as well as for the editor
  # one, because naming the webhook host is the specific mistake that produced
  # a 404 at the end of every consent flow.
  assert {
    condition     = output.n8n_oauth_callback_url == "https://n8n.test.example.com/rest/oauth2-credential/callback"
    error_message = "The OAuth callback URL must sit on the editor host; got ${output.n8n_oauth_callback_url}."
  }

  assert {
    condition     = !startswith(output.n8n_oauth_callback_url, output.n8n_webhook_url)
    error_message = "The OAuth callback URL must never sit on the webhook host: that host routes only the webhook prefixes, to pods serving no /rest routes."
  }
}

# k8s_ingress_host is documented as "only used when create_ingress = true", and
# homelab-split-ingress leaves it unset for that reason. The editor base URL
# must honour that: sourcing it from k8s_ingress_host would let a value the
# docs call ignored decide which host receives OAuth2 callbacks.
run "the_editor_base_url_ignores_k8s_ingress_host_when_no_ingress_is_created" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"
    create_ingress   = false
    k8s_ingress_host = "stale.test.example.com"
    n8n_webhook_url  = "https://hooks.test.example.com"
  }

  assert {
    condition     = local.k8s_values_editor.editor.url == "https://n8n.test.example.com"
    error_message = "With create_ingress = false the editor base URL must come from n8n_domain, not k8s_ingress_host."
  }
}

run "the_webhook_url_output_falls_back_to_the_editor_url" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"
  }

  # The single-hostname default, which is what four of the five examples run:
  # n8n advertises webhooks on the same name it serves the editor on.
  assert {
    condition     = output.n8n_webhook_url == output.n8n_url
    error_message = "Without n8n_webhook_url the advertised base URL must equal n8n_url; got ${output.n8n_webhook_url} and ${output.n8n_url}."
  }
}

run "the_webhook_url_output_follows_the_routed_host_not_N8N_HOST" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"

    # The one case where the two URL outputs legitimately disagree, and the
    # case the fallback assertion above cannot see because it never sets this.
    k8s_ingress_host = "routed.test.example.com"
    n8n_domain       = "canonical.test.example.com"
  }

  # WEBHOOK_URL falls back to the hostname the Ingress actually routes, because
  # that is the name an external caller can reach. n8n_url reports n8n_domain,
  # the editor's own name. Asserted rather than left implied: the output's first
  # description claimed the two were equal until n8n_webhook_url was set, which
  # is true only while k8s_ingress_host is unset.
  assert {
    condition     = output.n8n_webhook_url == "https://routed.test.example.com"
    error_message = "The advertised webhook base URL must follow k8s_ingress_host when set; got ${output.n8n_webhook_url}."
  }

  assert {
    condition     = output.n8n_url == "https://canonical.test.example.com"
    error_message = "n8n_url must report n8n_domain; got ${output.n8n_url}."
  }
}

run "kubernetes_ingress_normalizes_case_variant_duplicates" {
  command = plan

  variables {
    postgres_backend           = "cnpg"
    redis_backend              = "valkey"
    create_ingress             = true
    k8s_ingress_cluster_issuer = "letsencrypt-prod"

    # Passes the variable's own duplicate validation, which compares strings
    # exactly, and would still render two rules for one hostname. Kubernetes
    # accepts that Ingress and ingress-nginx picks one rule arbitrarily.
    n8n_additional_domains = ["N8N.Test.Example.com"]
  }

  assert {
    condition     = local.k8s_ingress_hosts == tolist(["n8n.test.example.com"])
    error_message = "A domain differing from the canonical hostname only in case must collapse to one rule."
  }
}

# A mixed-case k8s_ingress_host passed every existing check (n8n_domain's
# FQDN validation accepts A-Z) and produced a lowercased Ingress host list,
# but the TLS Secret name, the editor base URL and the webhook URL fallback
# all kept the caller's original case: a RFC 1123 Secret name is
# lowercase-only, so the apply failed on a generated internal name with an
# error that never mentioned casing, and the two URL locals disagreed with
# the routed, lowercased Ingress host.
run "a_mixed_case_ingress_host_normalizes_everywhere_it_is_used" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"
    create_ingress   = true
    k8s_ingress_host = "Editor.Test.Example.Com"
  }

  assert {
    condition     = local.k8s_ingress_host_effective == "editor.test.example.com"
    error_message = "k8s_ingress_host_effective must lower-case the override branch."
  }

  assert {
    condition     = local.k8s_ingress_tls_secret == "editor-test-example-com-tls"
    error_message = "The TLS Secret name must derive from the lower-cased host; Kubernetes Secret names are lowercase-only RFC 1123 subdomains."
  }

  assert {
    condition     = local.k8s_editor_base_url == "https://editor.test.example.com"
    error_message = "The editor base URL must use the lower-cased host."
  }

  assert {
    condition     = local.k8s_webhook_url == "https://editor.test.example.com"
    error_message = "The webhook URL fallback must use the lower-cased host."
  }
}

# F-046: k8s_ingress_host becomes an Ingress host and the webhook fallback
# address, so a typo used to be served rather than caught at plan time.
run "k8s_ingress_host_rejects_a_malformed_hostname" {
  command = plan

  variables {
    k8s_ingress_host = "not a host"
  }

  expect_failures = [var.k8s_ingress_host]
}

run "k8s_ingress_host_empty_string_still_falls_back" {
  command = plan

  variables {
    k8s_ingress_host = ""
  }

  assert {
    condition     = var.k8s_ingress_host == ""
    error_message = "The empty string must stay the documented fall-back-to-n8n_domain spelling, not a rejected hostname."
  }
}

# n8n_domain itself normalizes the same way when no k8s_ingress_host override
# is set, since it is what the core Secret's N8N_HOST, the editor/webhook URL fallbacks and the
# TLS secret name all fall back to.
run "a_mixed_case_n8n_domain_normalizes_everywhere_it_is_used" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"
    create_ingress   = true
    n8n_domain       = "N8N.Test.Example.com"
  }

  assert {
    condition     = local.n8n_domain == "n8n.test.example.com"
    error_message = "n8n_domain must be lower-cased once at its single source."
  }

  assert {
    condition     = nonsensitive(kubernetes_secret.n8n[0].data["N8N_HOST"]) == "n8n.test.example.com"
    error_message = "N8N_HOST in the core Secret (kept for a chart 1.x rollback) must be lower-cased like every other name derived from n8n_domain."
  }

  assert {
    condition     = local.k8s_ingress_tls_secret == "n8n-test-example-com-tls"
    error_message = "The TLS Secret name must derive from the lower-cased n8n_domain fallback."
  }

  assert {
    condition     = local.k8s_values_webhook.webhook.url == "https://n8n.test.example.com" && local.k8s_values_editor.editor.url == "https://n8n.test.example.com"
    error_message = "Both URLs the chart builds n8n's addresses from must carry the lower-cased n8n_domain."
  }

  assert {
    condition     = output.n8n_url == "https://n8n.test.example.com"
    error_message = "n8n_url must report the lower-cased n8n_domain."
  }
}

run "webhook_ingress_is_absent_when_the_caller_owns_routing" {
  command = plan

  variables {
    postgres_backend = "cnpg"
    redis_backend    = "valkey"
    create_ingress   = false

    # Supported alongside create_ingress = false: the caller routes the names
    # itself. Nothing here may warn about a certificate the module was never
    # asked to issue.
    n8n_additional_domains = ["hooks.test.example.com"]
  }

  assert {
    condition     = local.k8s_values_ingress.ingress.enabled == false
    error_message = "create_ingress = false must leave the chart's main Ingress off."
  }

  # Chart 2.0 renders its webhook Ingress whenever ingress.enabled and the
  # webhook processors are on, with no switch of its own, so it follows the main
  # Ingress off. What the module does control is the TLS list: ungated, a
  # caller who had taken over routing still got a chart-owned webhook Ingress
  # asking for a certificate for names they route themselves.
  assert {
    condition = (
      length(local.k8s_values_ingress.ingress.hosts) == 0 &&
      length(local.k8s_values_ingress.ingress.tls) == 0 &&
      length(local.k8s_values_ingress.ingress.webhook.tls) == 0
    )
    error_message = "create_ingress = false must leave both Ingresses with no hosts and no TLS block, so nothing requests a certificate for names the caller routes."
  }
}


# ── Workload controls actually reach the pods ─────────────────────────────────
# These inputs were declared, validated and documented for a long time while
# reaching nothing on this platform: they were only ever rendered into a Helm
# release that no longer exists. Setting one and having it silently discarded
# is worse than not offering it, so each is asserted against the rendered
# values tree rather than trusted to stay wired.

# The chart reads these from the TOP-LEVEL executions block (templates/_env.tpl,
# n8n.chartEnv). An earlier version of this run asserted them under
# config.executions, a key the chart never reads, so the test passed while the
# values were silently dropped. Asserting against k8s_values_final rather than an
# intermediate local keeps a merge-order mistake from reintroducing that.
run "execution_limits_and_pruning_reach_the_chart" {
  command = plan

  variables {
    n8n_execution_timeout     = 3600
    n8n_execution_timeout_max = 7200
    n8n_pruning_max_age       = 168
    n8n_pruning_max_count     = 15000
  }

  assert {
    condition     = local.k8s_values_final.executions.timeout == 3600
    error_message = "n8n_execution_timeout must reach the chart's top-level executions.timeout."
  }

  assert {
    condition     = local.k8s_values_final.executions.timeoutMax == 7200
    error_message = "n8n_execution_timeout_max must reach the chart's top-level executions.timeoutMax."
  }

  # n8n_execution_concurrency_limit is not on this list: chart 2.0.0 removed
  # executions.concurrency, and the limit travels as an env.worker entry. See
  # execution_concurrency_limit_reaches_env_worker_only.
  assert {
    condition     = local.k8s_values_final.executions.pruning.enabled == true && local.k8s_values_final.executions.pruning.maxAge == 168
    error_message = "Pruning must stay enabled with n8n_pruning_max_age reaching executions.pruning.maxAge."
  }

  assert {
    condition     = local.k8s_values_final.executions.pruning.maxCount == 15000
    error_message = "n8n_pruning_max_count must reach the chart's top-level executions.pruning.maxCount."
  }

  # The dead subtree must stay dead: config.executions is not a key the chart
  # reads, so rendering it again would be a silent no-op wearing the costume of
  # configuration.
  assert {
    condition     = !contains(keys(local.k8s_values_final.config), "executions")
    error_message = "config.executions must not be rendered; the chart only reads the top-level executions block."
  }
}

# F-015: the numeric execution/pruning inputs above used to accept anything a
# `number` admits; each now floors and bounds to the spellings n8n actually
# defines. One rejection probe per input, plus the execution_timeout_max
# cross-check against execution_timeout.
run "execution_timeout_rejects_a_fraction" {
  command = plan

  variables {
    n8n_execution_timeout = 3600.5
  }

  expect_failures = [var.n8n_execution_timeout]
}

run "execution_timeout_rejects_zero" {
  command = plan

  variables {
    n8n_execution_timeout = 0
  }

  expect_failures = [var.n8n_execution_timeout]
}

run "execution_timeout_accepts_the_disabled_spelling" {
  command = plan

  variables {
    n8n_execution_timeout = -1
  }

  assert {
    condition     = local.k8s_values_final.executions.timeout == -1
    error_message = "-1 must still disable the timeout."
  }
}

run "execution_timeout_max_rejects_a_fraction" {
  command = plan

  variables {
    n8n_execution_timeout_max = 7200.5
  }

  expect_failures = [var.n8n_execution_timeout_max]
}

run "execution_timeout_max_rejects_a_ceiling_below_the_default" {
  command = plan

  variables {
    n8n_execution_timeout     = 7200
    n8n_execution_timeout_max = 3600
  }

  expect_failures = [var.n8n_execution_timeout_max]
}

run "execution_timeout_max_allows_an_unlimited_ceiling_over_a_finite_default" {
  command = plan

  variables {
    n8n_execution_timeout     = 7200
    n8n_execution_timeout_max = -1
  }

  assert {
    condition     = local.k8s_values_final.executions.timeoutMax == -1
    error_message = "An unlimited ceiling (-1) must be allowed over any finite default."
  }
}

run "pruning_max_age_rejects_a_fraction" {
  command = plan

  variables {
    n8n_pruning_max_age = 168.5
  }

  expect_failures = [var.n8n_pruning_max_age]
}

run "pruning_max_age_rejects_zero" {
  command = plan

  variables {
    n8n_pruning_max_age = 0
  }

  expect_failures = [var.n8n_pruning_max_age]
}

run "pruning_max_count_rejects_a_fraction" {
  command = plan

  variables {
    n8n_pruning_max_count = 15000.5
  }

  expect_failures = [var.n8n_pruning_max_count]
}

run "pruning_max_count_accepts_zero_as_no_limit" {
  command = plan

  variables {
    n8n_pruning_max_count = 0
  }

  assert {
    condition     = local.k8s_values_final.executions.pruning.maxCount == 0
    error_message = "0 must still mean no count limit."
  }
}

# n8n_pruning_enabled, n8n_pruning_hard_delete_buffer,
# n8n_pruning_hard_delete_interval and n8n_pruning_soft_delete_interval: the
# four pruning inputs the fork carried that this module lacked. enabled
# defaults true (today's hardcoded value, unchanged); the three cadence
# inputs default null and are merged into executions.pruning only when set,
# so an unconfigured deployment renders exactly what it always has (chart's
# own hardDeleteBuffer/hardDeleteInterval/softDeleteInterval defaults apply
# via Helm's values merge, same as before these inputs existed).
run "pruning_cadence_defaults_render_no_keys" {
  command = plan

  assert {
    condition     = local.k8s_values_final.executions.pruning.enabled == true
    error_message = "n8n_pruning_enabled must default to true, matching today's hardcoded value."
  }

  assert {
    condition = !(
      contains(keys(local.k8s_values_final.executions.pruning), "hardDeleteBuffer") ||
      contains(keys(local.k8s_values_final.executions.pruning), "hardDeleteInterval") ||
      contains(keys(local.k8s_values_final.executions.pruning), "softDeleteInterval")
    )
    error_message = "At the defaults, none of the three cadence keys may be rendered: the chart's own values.yaml defaults must be what applies, exactly as before these inputs existed."
  }
}

run "pruning_disabled_reaches_the_chart" {
  command = plan

  variables {
    n8n_pruning_enabled = false
  }

  assert {
    condition     = local.k8s_values_final.executions.pruning.enabled == false
    error_message = "n8n_pruning_enabled must reach the chart's top-level executions.pruning.enabled."
  }

  assert {
    condition     = local.k8s_values_final.executions.pruning.maxAge == 336 && local.k8s_values_final.executions.pruning.maxCount == 10000
    error_message = "maxAge/maxCount must still render while pruning is disabled, so the policy resumes unchanged if it is switched back on."
  }
}

run "pruning_cadence_inputs_reach_the_chart_when_set" {
  command = plan

  variables {
    n8n_pruning_hard_delete_buffer   = 2
    n8n_pruning_hard_delete_interval = 30
    n8n_pruning_soft_delete_interval = 120
  }

  assert {
    condition = (
      local.k8s_values_final.executions.pruning.hardDeleteBuffer == 2 &&
      local.k8s_values_final.executions.pruning.hardDeleteInterval == 30 &&
      local.k8s_values_final.executions.pruning.softDeleteInterval == 120
    )
    error_message = "Each pruning cadence input must reach its chart key: the chart renders the EXECUTIONS_DATA_*DELETE* env vars from exactly these."
  }
}

run "pruning_hard_delete_buffer_rejects_a_fraction" {
  command = plan

  variables {
    n8n_pruning_hard_delete_buffer = 1.5
  }

  expect_failures = [var.n8n_pruning_hard_delete_buffer]
}

run "pruning_hard_delete_buffer_rejects_zero" {
  command = plan

  variables {
    n8n_pruning_hard_delete_buffer = 0
  }

  expect_failures = [var.n8n_pruning_hard_delete_buffer]
}

run "pruning_hard_delete_interval_rejects_a_fraction" {
  command = plan

  variables {
    n8n_pruning_hard_delete_interval = 15.5
  }

  expect_failures = [var.n8n_pruning_hard_delete_interval]
}

run "pruning_hard_delete_interval_rejects_zero" {
  command = plan

  variables {
    n8n_pruning_hard_delete_interval = 0
  }

  expect_failures = [var.n8n_pruning_hard_delete_interval]
}

run "pruning_soft_delete_interval_rejects_a_fraction" {
  command = plan

  variables {
    n8n_pruning_soft_delete_interval = 60.5
  }

  expect_failures = [var.n8n_pruning_soft_delete_interval]
}

run "pruning_soft_delete_interval_rejects_zero" {
  command = plan

  variables {
    n8n_pruning_soft_delete_interval = 0
  }

  expect_failures = [var.n8n_pruning_soft_delete_interval]
}

# The three cadence env names are reserved exact names (no EXECUTIONS_DATA_
# prefix in n8n_managed_env_prefixes), same shape as the EXECUTIONS_DATA_SAVE_*
# reservations above.
run "pruning_hard_delete_buffer_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "EXECUTIONS_DATA_HARD_DELETE_BUFFER", value = "2" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

run "pruning_hard_delete_interval_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL", value = "30" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

run "pruning_soft_delete_interval_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL", value = "120" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

# n8n_timezone: shape only, since the IANA database is not readable from
# Terraform. A three-segment zone (America/Argentina/Buenos_Aires) and an
# Etc/GMT+5-style offset must both still pass.
run "timezone_rejects_an_empty_string" {
  command = plan

  variables {
    n8n_timezone = ""
  }

  expect_failures = [var.n8n_timezone]
}

run "timezone_rejects_a_space_separated_name" {
  command = plan

  variables {
    n8n_timezone = "New York"
  }

  expect_failures = [var.n8n_timezone]
}

run "timezone_accepts_a_three_segment_zone" {
  command = plan

  variables {
    n8n_timezone = "America/Argentina/Buenos_Aires"
  }

  assert {
    condition     = local.k8s_values_config.config.timezone == "America/Argentina/Buenos_Aires"
    error_message = "A three-segment IANA zone must still be accepted and rendered."
  }
}

# n8n's environment variable reference documents
# N8N_COMPRESSION_NODE_MAX_DECOMPRESSED_SIZE_BYTES and
# N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES. An earlier version of this module
# emitted both without the NODE_ infix, so n8n never saw them and silently
# fell back to its own limits; the misspellings were also absent from
# n8n_managed_env_names, which left the correct names free for n8n_extra_env
# and would have produced a duplicate env entry once the names were aligned.
run "the_compression_limits_render_the_names_n8n_reads" {
  command = plan

  variables {
    n8n_compression_max_decompressed_size_bytes = 1073741824
    n8n_compression_max_zip_entries             = 250
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_COMPRESSION_NODE_MAX_DECOMPRESSED_SIZE_BYTES", null) == "1073741824")
    error_message = "n8n_compression_max_decompressed_size_bytes must render as N8N_COMPRESSION_NODE_MAX_DECOMPRESSED_SIZE_BYTES; without the NODE_ infix n8n ignores it."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES", null) == "250")
    error_message = "n8n_compression_max_zip_entries must render as N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES; without the NODE_ infix n8n ignores it."
  }

  # Every name the module renders into an env map must be reserved, or the
  # escape hatch can set the same variable a second time: merge() would let the
  # caller's value silently replace the module's, and where the chart computes
  # the name itself its n8n.validateEnv would fail the render. See also
  # every_name_the_module_can_render_into_an_env_map_is_reserved, which turns
  # every optional input on at once.
  assert {
    condition = nonsensitive(alltrue([
      for name in concat(keys(local.n8n_env_shared), keys(local.n8n_env_worker), keys(local.n8n_env_task_runner)) :
      contains(local.n8n_managed_env_names, name) ||
      anytrue([for p in local.n8n_managed_env_prefixes : startswith(name, p)])
    ]))
    error_message = "Every name the module renders into env.shared, env.worker or env.taskRunner must be reserved in n8n_managed_env_names or covered by a managed prefix."
  }
}

# _helpers.tpl's n8n.taskRunnerContainer helper renders
# `toYaml .Values.taskRunners.resources` into the sidecar container. The
# module used to write these four quantities under resources.taskRunner, a
# key no template in the chart reads and which the top-level resources block
# (main, worker, webhookProcessor) does not define, so every sidecar ran on
# the chart's own 100m/256Mi defaults no matter what the caller set.
run "the_task_runner_resources_reach_the_sidecar_not_a_dead_key" {
  command = plan

  variables {
    n8n_task_runners_enabled       = true
    n8n_task_runner_cpu_request    = "250m"
    n8n_task_runner_cpu_limit      = "1500m"
    n8n_task_runner_memory_request = "640Mi"
    n8n_task_runner_memory_limit   = "2Gi"
  }

  assert {
    condition = (
      local.k8s_values_task_runners.taskRunners.resources.requests.cpu == "250m" &&
      local.k8s_values_task_runners.taskRunners.resources.requests.memory == "640Mi" &&
      local.k8s_values_task_runners.taskRunners.resources.limits.cpu == "1500m" &&
      local.k8s_values_task_runners.taskRunners.resources.limits.memory == "2Gi"
    )
    error_message = "The n8n_task_runner_* quantities must render into taskRunners.resources, the only key the chart reads for the sidecar container."
  }

  # Guards the regression directly: back under resources.taskRunner the
  # values are still in the values tree, still visible in `helm get values`,
  # and still read by nothing.
  assert {
    condition     = !contains(keys(local.k8s_values_resources.resources), "taskRunner")
    error_message = "The top-level resources block must not carry a taskRunner key; the chart defines main, worker and webhookProcessor there and reads nothing else."
  }
}

# -1 leaves n8n's own default in place, so the worker's --concurrency flag
# (n8n_worker_concurrency, or n8n's own 10 while that is null) governs: this used
# to default to 100, which every worker read independently with no coordination
# between them (a live finding, see CHANGELOG and the locals.tf comment above
# k8s_values_executions). Chart 2.0.0 removed executions.concurrency, so the limit
# is an env.worker entry, emitted only when it is not -1: at the default nothing
# reaches any pod, and queueMode.workerConcurrency is omitted too because
# n8n_worker_concurrency defaults to null.
run "execution_concurrency_limit_defaults_to_unset_so_worker_concurrency_governs" {
  command = plan

  assert {
    condition     = var.n8n_execution_concurrency_limit == -1
    error_message = "n8n_execution_concurrency_limit must default to -1, so the worker's own --concurrency flag (n8n_worker_concurrency) governs instead of a fixed instance-wide cap."
  }

  assert {
    condition     = !contains(keys(local.n8n_env_worker), "N8N_CONCURRENCY_PRODUCTION_LIMIT")
    error_message = "The default -1 must send nothing: N8N_CONCURRENCY_PRODUCTION_LIMIT must not reach env.worker."
  }

  assert {
    condition     = !contains(keys(local.k8s_values_final.executions), "concurrency")
    error_message = "Chart 2.0.0 removed executions.concurrency; its schema rejects the key, so the module must never render it."
  }

  assert {
    condition     = var.n8n_worker_concurrency == null && !contains(keys(local.k8s_values_final.queueMode), "workerConcurrency")
    error_message = "n8n_worker_concurrency defaults to null, which must omit queueMode.workerConcurrency so the chart's own empty default applies and workers fall back to n8n's own 10."
  }
}

run "execution_concurrency_limit_rejects_zero" {
  command = plan

  variables {
    n8n_execution_concurrency_limit = 0
  }

  expect_failures = [var.n8n_execution_concurrency_limit]
}

run "execution_concurrency_limit_rejects_a_fraction" {
  command = plan

  variables {
    n8n_execution_concurrency_limit = 2.5
  }

  expect_failures = [var.n8n_execution_concurrency_limit]
}

# executions.data (saveOnError/saveOnSuccess/saveOnProgress/saveManualExecutions)
# is rendered unconditionally by the chart, so unlike the limits above there is
# no "stays dead" half to prove: the defaults already match what the chart
# would bake in on its own, and this proves both the default wiring and a
# caller override reach the same top-level executions.data key.
run "execution_data_save_settings_reach_the_chart" {
  command = plan

  assert {
    condition = (
      local.k8s_values_final.executions.data.saveOnError == "all" &&
      local.k8s_values_final.executions.data.saveOnSuccess == "all" &&
      local.k8s_values_final.executions.data.saveOnProgress == false &&
      local.k8s_values_final.executions.data.saveManualExecutions == true
    )
    error_message = "The four n8n_executions_data_save_* defaults must reach executions.data unchanged, matching n8n's own defaults (all/all/false/true)."
  }
}

run "execution_data_save_settings_can_be_overridden" {
  command = plan

  variables {
    n8n_executions_data_save_on_success        = "none"
    n8n_executions_data_save_on_error          = "none"
    n8n_executions_data_save_on_progress       = true
    n8n_executions_data_save_manual_executions = false
  }

  assert {
    condition = (
      local.k8s_values_final.executions.data.saveOnError == "none" &&
      local.k8s_values_final.executions.data.saveOnSuccess == "none" &&
      local.k8s_values_final.executions.data.saveOnProgress == true &&
      local.k8s_values_final.executions.data.saveManualExecutions == false
    )
    error_message = "Each n8n_executions_data_save_* input must reach its own executions.data key independently."
  }
}

run "execution_data_save_on_success_rejects_an_unknown_enum_value" {
  command = plan

  variables {
    n8n_executions_data_save_on_success = "first"
  }

  expect_failures = [var.n8n_executions_data_save_on_success]
}

run "execution_data_save_on_error_rejects_an_unknown_enum_value" {
  command = plan

  variables {
    n8n_executions_data_save_on_error = "sometimes"
  }

  expect_failures = [var.n8n_executions_data_save_on_error]
}

# The duplicate-key hazard this reserved list exists to prevent: all four
# names are rendered by the chart from executions.data unconditionally, with
# no EXECUTIONS_DATA_SAVE_ prefix in n8n_managed_env_prefixes to catch them
# generically (unlike DB_/QUEUE_/N8N_RUNNERS_), so each is reserved by its
# exact name instead.
run "execution_data_save_names_are_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "EXECUTIONS_DATA_SAVE_ON_SUCCESS", value = "none" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

run "execution_data_save_manual_executions_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS", value = "false" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

# F-047/F-048: the two compression limits and n8n_task_runner_timeout gain the
# same whole-number floor their siblings got in round 1.
run "compression_max_decompressed_size_rejects_a_fraction" {
  command = plan

  variables {
    n8n_compression_max_decompressed_size_bytes = 1073741824.5
  }

  expect_failures = [var.n8n_compression_max_decompressed_size_bytes]
}

run "compression_max_zip_entries_rejects_a_fraction" {
  command = plan

  variables {
    n8n_compression_max_zip_entries = 250.5
  }

  expect_failures = [var.n8n_compression_max_zip_entries]
}

run "task_runner_timeout_rejects_a_fraction" {
  command = plan

  variables {
    n8n_task_runner_timeout = 300.5
  }

  expect_failures = [var.n8n_task_runner_timeout]
}

run "editor_and_package_policy_reach_the_pods" {
  command = plan

  variables {
    n8n_templates_enabled                  = false
    n8n_personalization_enabled            = false
    n8n_community_packages_prevent_loading = true
    n8n_unverified_packages_enabled        = false
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_TEMPLATES_ENABLED", null) == "false")
    error_message = "n8n_templates_enabled must render N8N_TEMPLATES_ENABLED into env.shared."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_PERSONALIZATION_ENABLED", null) == "false")
    error_message = "n8n_personalization_enabled must render N8N_PERSONALIZATION_ENABLED into env.shared."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_COMMUNITY_PACKAGES_PREVENT_LOADING", null) == "true")
    error_message = "n8n_community_packages_prevent_loading must render N8N_COMMUNITY_PACKAGES_PREVENT_LOADING."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_UNVERIFIED_PACKAGES_ENABLED", null) == "false")
    error_message = "An explicit false for n8n_unverified_packages_enabled must render, to state the stricter behavior rather than lean on n8n's default."
  }
}

run "postgres_tls_states_its_choice_either_way" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled = false
  }

  # Rendered explicitly rather than omitted: an in-cluster pooler terminating
  # SSL upstream is exactly when this matters, and a missing variable would
  # leave n8n on its own default instead of the caller's choice.
  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "DB_POSTGRESDB_SSL_ENABLED", null) == "false")
    error_message = "db_postgresdb_ssl_enabled = false must still render DB_POSTGRESDB_SSL_ENABLED explicitly."
  }
}

# ── No licensed feature may be rendered ───────────────────────────────────────
# The module deploys Community-edition n8n only. Nothing here should be able to
# put a licence key, a licensed env var, or a multi-main topology in front of
# the pods, asserting on the name families rather than on individual variables
# is what makes this catch a licensed feature added later.

run "no_licensed_env_var_is_rendered" {
  command = plan

  assert {
    condition = nonsensitive(length([
      for name in concat(keys(local.n8n_env_shared), keys(local.n8n_env_worker), keys(local.n8n_env_task_runner)) :
      name if startswith(name, "N8N_LICENSE_") || startswith(name, "N8N_MULTI_MAIN_") || startswith(name, "N8N_LOG_STREAMING_")
    ]) == 0)
    error_message = "A licence-gated env var reached the pods. This module deploys Community-edition n8n and carries no licence."
  }
}

run "no_licence_or_multi_main_block_reaches_the_chart" {
  command = plan

  assert {
    condition     = !contains(keys(local.k8s_values_final), "license") && !contains(keys(local.k8s_values_final), "multiMain")
    error_message = "The chart values still carry a license or multiMain block; both are licensed features this module does not offer."
  }
}

run "task_runner_timeouts_are_gated_on_task_runners" {
  command = plan

  variables {
    n8n_task_runners_enabled = false

    # Set, so the gate and not the null default is what keeps the name out.
    n8n_task_runner_timeout = 300
  }

  assert {
    condition = nonsensitive(length([
      for name in concat(keys(local.n8n_env_shared), keys(local.n8n_env_worker), keys(local.n8n_env_task_runner)) :
      name if startswith(name, "N8N_RUNNERS_")
    ]) == 0)
    error_message = "Task-runner env vars must not be rendered when task runners are disabled."
  }
}

# The idle-shutdown timeout has to reach the task-runner SIDECAR, and the env
# maps reach the n8n containers only (env.taskRunner reaches the sidecar, but the
# chart already computes this name there from the launcher key). Emitting it in
# env.shared meant the input silently did nothing: callers set 0 and the sidecar
# stayed on the chart's default of 15.
run "the_runner_idle_shutdown_reaches_the_sidecar_not_the_n8n_containers" {
  command = plan

  variables {
    n8n_task_runners_enabled              = true
    n8n_task_runner_auto_shutdown_timeout = 0
  }

  assert {
    condition     = local.k8s_values_task_runners.taskRunners.launcher.autoShutdownTimeout == 0
    error_message = "The idle-shutdown timeout must be set on taskRunners.launcher.autoShutdownTimeout, the only key the chart renders into the sidecar's environment."
  }

  # Guards the regression directly: if this ever moves into an env map it lands
  # on the n8n containers, where nothing reads it, or, in env.taskRunner, on a
  # name the chart computes itself and fails the render on.
  assert {
    condition = nonsensitive(!anytrue([
      for m in [local.n8n_env_shared, local.n8n_env_worker, local.n8n_env_task_runner] :
      contains(keys(m), "N8N_RUNNERS_AUTO_SHUTDOWN_TIMEOUT")
    ]))
    error_message = "N8N_RUNNERS_AUTO_SHUTDOWN_TIMEOUT must not be rendered into any env map; the launcher key is the one door the chart offers for the sidecar."
  }

  # The request timeout genuinely is an n8n-side setting, so it stays put. This
  # keeps the fix from over-correcting and moving both.
  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_RUNNERS_TASK_REQUEST_TIMEOUT", null) == tostring(var.n8n_task_runner_request_timeout))
    error_message = "N8N_RUNNERS_TASK_REQUEST_TIMEOUT is read by n8n itself and must stay in env.shared."
  }

  assert {
    condition     = !contains(keys(local.n8n_env_task_runner), "N8N_RUNNERS_TASK_REQUEST_TIMEOUT")
    error_message = "The request timeout is how long n8n waits for a runner to accept a task; the sidecar has no use for it."
  }
}

# F-015: both timeouts gain a whole-number floor.
run "task_runner_auto_shutdown_timeout_rejects_a_fraction" {
  command = plan

  variables {
    n8n_task_runner_auto_shutdown_timeout = 15.5
  }

  expect_failures = [var.n8n_task_runner_auto_shutdown_timeout]
}

run "task_runner_request_timeout_rejects_a_fraction" {
  command = plan

  variables {
    n8n_task_runner_request_timeout = 300.5
  }

  expect_failures = [var.n8n_task_runner_request_timeout]
}

run "task_runner_request_timeout_rejects_zero" {
  command = plan

  variables {
    n8n_task_runner_request_timeout = 0
  }

  expect_failures = [var.n8n_task_runner_request_timeout]
}

# ── Runner concurrency ───────────────────────────────────────────────────────
# The chart has no typed value for N8N_RUNNERS_MAX_CONCURRENCY, so it goes in
# the launcher ConfigMap's env-overrides, which is where the runner process
# actually reads it. Both runner types get it, and neither gets it when the
# input is null: JavaScript defaults to 10 and Python to 5, so any number this
# module invented as a default would silently move one of them.

run "runner_concurrency_reaches_both_runner_types" {
  command = plan

  variables {
    n8n_task_runners_enabled        = true
    n8n_task_runner_max_concurrency = 15
  }

  assert {
    condition = alltrue([
      for r in jsondecode(kubernetes_config_map_v1.task_runners_config[0].data["n8n-task-runners.json"])["task-runners"] :
      try(r["env-overrides"]["N8N_RUNNERS_MAX_CONCURRENCY"], null) == "15"
    ])
    error_message = "Both the javascript and python runner blocks must carry N8N_RUNNERS_MAX_CONCURRENCY, as the string \"15\": these are environment variables."
  }

  # The override must not displace what was already in each block.
  assert {
    condition = alltrue([
      try(jsondecode(kubernetes_config_map_v1.task_runners_config[0].data["n8n-task-runners.json"])["task-runners"][0]["env-overrides"]["N8N_RUNNERS_HEALTH_CHECK_SERVER_HOST"], null) == "0.0.0.0",
      try(jsondecode(kubernetes_config_map_v1.task_runners_config[0].data["n8n-task-runners.json"])["task-runners"][1]["env-overrides"]["N8N_RUNNERS_STDLIB_ALLOW"], null) == "*",
    ])
    error_message = "Merging the concurrency override must leave each runner's existing env-overrides in place."
  }
}

run "runner_concurrency_is_absent_when_the_caller_names_nothing" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
  }

  assert {
    condition = alltrue([
      for r in jsondecode(kubernetes_config_map_v1.task_runners_config[0].data["n8n-task-runners.json"])["task-runners"] :
      !contains(keys(r["env-overrides"]), "N8N_RUNNERS_MAX_CONCURRENCY")
    ])
    error_message = "With n8n_task_runner_max_concurrency null the key must be omitted entirely, leaving JavaScript on 10 and Python on 5."
  }
}

run "a_runner_concurrency_of_zero_is_rejected" {
  command = plan

  variables {
    n8n_task_runners_enabled        = true
    n8n_task_runner_max_concurrency = 0
  }

  expect_failures = [var.n8n_task_runner_max_concurrency]
}

# F-074: the Python runner's own parser (parse_allowlist) raises
# ConfigurationError on "*" mixed with named modules and refuses to start;
# the plan now says no instead of every main/worker pod crash-looping on it.
run "python_stdlib_allow_rejects_the_wildcard_mixed_with_named_modules" {
  command = plan

  variables {
    n8n_python_stdlib_allow = "*,json"
  }

  expect_failures = [var.n8n_python_stdlib_allow]
}

run "python_stdlib_allow_accepts_a_plain_module_list" {
  command = plan

  variables {
    n8n_python_stdlib_allow = "json,time,math"
  }

  assert {
    condition     = var.n8n_python_stdlib_allow == "json,time,math"
    error_message = "A comma list with no wildcard must still be accepted."
  }
}

# ── The external Redis path honours what the caller configured ────────────────
# Every value below was hardcoded in the rendered values tree at one point, so
# a caller-supplied port, ACL username, TLS flag or timeout reached nothing.

run "an_external_redis_uses_the_caller_port_and_username" {
  command = plan

  variables {
    redis_backend    = "external"
    redis_host       = "redis.internal.example.com"
    redis_port       = 6380
    redis_username   = "n8n"
    redis_auth_token = "not-a-real-token"
  }

  assert {
    condition     = local.k8s_values_redis.redis.port == 6380
    error_message = "redis_port must reach the chart on the external path; 6379 is only correct for the in-cluster Service."
  }

  assert {
    condition     = local.k8s_values_redis.redis.username == "n8n"
    error_message = "redis_username must reach the chart, otherwise an ACL-authenticated endpoint cannot be used at all."
  }
}

# The scaler and the workload must consume the same endpoint the same way, or
# autoscaling silently watches nothing: a hardcoded :6379 on a caller port, a
# plaintext dial against a TLS listener, or the default ACL user where n8n
# authenticates as a named one all leave the queue depth unreadable while the
# workload itself runs fine.
run "the_keda_trigger_matches_the_external_endpoint" {
  command = plan

  variables {
    k8s_keda_installed               = true
    redis_backend                    = "external"
    redis_host                       = "redis.internal.example.com"
    redis_port                       = 6380
    redis_username                   = "n8n"
    redis_auth_token                 = "not-a-real-token"
    redis_transit_encryption_enabled = true
  }

  assert {
    condition     = alltrue([for t in local.k8s_values_keda.keda.worker.triggers : t.metadata.address == "redis.internal.example.com:6380"])
    error_message = "The trigger address must carry the caller's port, not a hardcoded 6379."
  }

  assert {
    condition     = alltrue([for t in local.k8s_values_keda.keda.worker.triggers : try(t.metadata.enableTLS, null) == "true"])
    error_message = "With redis_transit_encryption_enabled, the trigger must set enableTLS or the scaler dials the TLS listener in plaintext."
  }

  assert {
    condition     = alltrue([for t in local.k8s_values_keda.keda.worker.triggers : try(t.metadata.username, null) == "n8n"])
    error_message = "The trigger must authenticate as the same ACL user n8n does."
  }

  assert {
    condition     = alltrue([for t in local.k8s_values_keda.keda.worker.triggers : try(t.metadata.passwordFromEnv, null) == "QUEUE_BULL_REDIS_PASSWORD"])
    error_message = "With an AUTH token set, the trigger must resolve it from the worker's QUEUE_BULL_REDIS_PASSWORD."
  }
}

# One input, three consumers, all of which must move together: n8n's own key
# prefix (N8N_REDIS_KEY_PREFIX), Bull's (redis.prefix -> QUEUE_BULL_PREFIX) and
# the KEDA listName. An earlier version moved only the KEDA half, so setting
# the input froze worker autoscaling against lists Bull never wrote to.
run "the_redis_key_prefix_moves_all_three_consumers_together" {
  command = plan

  variables {
    k8s_keda_installed = true
    redis_key_prefix   = "tenant-a"
  }

  assert {
    condition     = try(local.k8s_values_redis.redis.prefix, null) == "tenant-a"
    error_message = "redis_key_prefix must reach the chart's redis.prefix (QUEUE_BULL_PREFIX)."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_REDIS_KEY_PREFIX", null) == "tenant-a")
    error_message = "redis_key_prefix must reach n8n as N8N_REDIS_KEY_PREFIX."
  }

  assert {
    condition     = toset([for t in local.k8s_values_keda.keda.worker.triggers : t.metadata.listName]) == toset(["tenant-a:jobs:wait", "tenant-a:jobs:active"])
    error_message = "The KEDA listName must follow the same prefix Bull writes under."
  }
}

run "an_unset_redis_key_prefix_leaves_every_default_in_place" {
  command = plan

  variables {
    k8s_keda_installed = true
  }

  assert {
    condition     = !contains(keys(local.k8s_values_redis.redis), "prefix")
    error_message = "With no prefix set, redis.prefix must be omitted so Bull's own default applies."
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_REDIS_KEY_PREFIX"))
    error_message = "With no prefix set, N8N_REDIS_KEY_PREFIX must be omitted so n8n's own default applies."
  }

  assert {
    condition     = toset([for t in local.k8s_values_keda.keda.worker.triggers : t.metadata.listName]) == toset(["bull:jobs:wait", "bull:jobs:active"])
    error_message = "With no prefix set, the KEDA listName must stay on Bull's default prefix."
  }
}

# ── Bull queue worker tuning (redis.worker.*) ─────────────────────────────────
# lockDuration/lockRenewTime/stalledInterval share the chart's redis.worker
# block with timeout (n8n_termination_grace_period), which always renders;
# these three must merge in beside it without disturbing it.
run "queue_worker_lock_and_stall_settings_reach_the_chart" {
  command = plan

  variables {
    n8n_queue_worker_lock_duration    = 20000
    n8n_queue_worker_lock_renew_time  = 5000
    n8n_queue_worker_stalled_interval = 15000
  }

  assert {
    condition = (
      local.k8s_values_redis.redis.worker.lockDuration == 20000 &&
      local.k8s_values_redis.redis.worker.lockRenewTime == 5000 &&
      local.k8s_values_redis.redis.worker.stalledInterval == 15000
    )
    error_message = "n8n_queue_worker_lock_duration/_lock_renew_time/_stalled_interval must reach redis.worker.lockDuration/lockRenewTime/stalledInterval."
  }

  assert {
    condition     = local.k8s_values_redis.redis.worker.timeout == var.n8n_termination_grace_period
    error_message = "redis.worker.timeout must still carry n8n_termination_grace_period; the three new keys must not displace it."
  }
}

run "queue_worker_lock_and_stall_settings_stay_unset_by_default" {
  command = plan

  assert {
    condition = (
      !contains(keys(local.k8s_values_redis.redis.worker), "lockDuration") &&
      !contains(keys(local.k8s_values_redis.redis.worker), "lockRenewTime") &&
      !contains(keys(local.k8s_values_redis.redis.worker), "stalledInterval")
    )
    error_message = "With all three inputs left null, none of lockDuration/lockRenewTime/stalledInterval may render; the chart's own defaults (60000/10000/30000ms) must apply unstated."
  }
}

run "queue_worker_lock_duration_rejects_a_value_below_the_chart_minimum" {
  command = plan

  variables {
    n8n_queue_worker_lock_duration = 500
  }

  expect_failures = [var.n8n_queue_worker_lock_duration]
}

run "queue_worker_lock_duration_rejects_a_fraction" {
  command = plan

  variables {
    n8n_queue_worker_lock_duration = 60000.5
  }

  expect_failures = [var.n8n_queue_worker_lock_duration]
}

run "queue_worker_lock_renew_time_rejects_a_value_below_the_chart_minimum" {
  command = plan

  variables {
    n8n_queue_worker_lock_renew_time = 500
  }

  expect_failures = [var.n8n_queue_worker_lock_renew_time]
}

run "queue_worker_stalled_interval_rejects_zero" {
  command = plan

  variables {
    n8n_queue_worker_stalled_interval = 0
  }

  expect_failures = [var.n8n_queue_worker_stalled_interval]
}

run "queue_worker_stalled_interval_rejects_a_fraction" {
  command = plan

  variables {
    n8n_queue_worker_stalled_interval = 1500.5
  }

  expect_failures = [var.n8n_queue_worker_stalled_interval]
}

# Lowering the lock duration to the chart's own renewal default or below,
# while leaving the renewal interval null, guarantees the lock expires at or
# before the first renewal: the effective-value cross-check must catch it.
run "lowering_lock_duration_to_the_renewal_default_without_a_renewal_override_is_rejected" {
  command = plan

  variables {
    n8n_queue_worker_lock_duration = 10000
  }

  expect_failures = [var.n8n_queue_worker_lock_renew_time]
}

# Setting the renewal interval explicitly below the lowered duration clears
# the same warning.
run "lowering_lock_duration_with_an_explicit_lower_renewal_is_accepted" {
  command = plan

  variables {
    n8n_queue_worker_lock_duration   = 10000
    n8n_queue_worker_lock_renew_time = 5000
  }

  assert {
    condition     = local.k8s_values_redis.redis.worker.lockDuration == 10000
    error_message = "A lock duration lowered to the chart's renewal default, paired with an explicit lower renewal interval, must still reach redis.worker.lockDuration."
  }
}

# QUEUE_ is a module-managed prefix (n8n_managed_env_prefixes); this proves
# the specific new names, not just the prefix mechanism in the abstract.
run "queue_worker_lock_duration_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "QUEUE_WORKER_LOCK_DURATION", value = "20000" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

run "queue_worker_stalled_interval_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "QUEUE_WORKER_STALLED_INTERVAL", value = "15000" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_keda_trigger_carries_no_auth_metadata_without_auth" {
  command = plan

  variables {
    k8s_keda_installed = true
    redis_backend      = "external"
    redis_host         = "redis.internal.example.com"
  }

  assert {
    condition = alltrue([
      for t in local.k8s_values_keda.keda.worker.triggers :
      !contains(keys(t.metadata), "passwordFromEnv") && !contains(keys(t.metadata), "enableTLS") && !contains(keys(t.metadata), "username")
    ])
    error_message = "On a no-auth plaintext endpoint the trigger must carry none of passwordFromEnv, enableTLS or username: naming an env var that does not exist authenticates with an empty password against a server expecting none."
  }
}

# The chart's deployments guard the QUEUE_BULL_REDIS_PASSWORD secretKeyRef on
# `if and .name .key`, so an omitted passwordSecret renders no reference at
# all. Rendered unconditionally, it named "n8n-redis-secret" on the no-auth
# external path - a Secret the module only creates when auth is active - and
# every pod sat in CreateContainerConfigError over a Secret that never existed.
run "an_external_redis_without_auth_renders_no_password_secret" {
  command = plan

  variables {
    redis_backend = "external"
    redis_host    = "redis.internal.example.com"
  }

  assert {
    condition     = !contains(keys(local.k8s_values_redis.redis), "passwordSecret")
    error_message = "With no AUTH token, no passwordSecret may be rendered: it would point the pods at a Secret the module does not create."
  }

  assert {
    condition     = length(kubernetes_secret.n8n_redis) == 0
    error_message = "No module-managed Redis Secret should exist on the no-auth path."
  }
}

run "an_external_redis_with_auth_renders_the_password_secret" {
  command = plan

  variables {
    redis_backend    = "external"
    redis_host       = "redis.internal.example.com"
    redis_auth_token = "not-a-real-token"
  }

  assert {
    condition     = try(local.k8s_values_redis.redis.passwordSecret.name, null) == "n8n-redis-secret" && try(local.k8s_values_redis.redis.passwordSecret.key, null) == "password"
    error_message = "With an AUTH token, passwordSecret must point at the module-managed n8n-redis-secret."
  }

  # The reference alone is not enough - this PR exists because a reference to
  # a Secret nothing creates is a broken deployment. Assert the Secret too.
  assert {
    condition     = length(kubernetes_secret.n8n_redis) == 1
    error_message = "The module must create the Secret the passwordSecret reference names."
  }
}

run "the_in_cluster_queue_still_renders_its_password_secret" {
  command = plan

  assert {
    condition     = try(local.k8s_values_redis.redis.passwordSecret.name, null) == "n8n-redis-auth" && try(local.k8s_values_redis.redis.passwordSecret.key, null) == "redis-password"
    error_message = "The valkey path always has a module-generated credential, so passwordSecret must keep pointing at it."
  }
}

run "the_in_cluster_queue_ignores_external_connection_inputs" {
  command = plan

  variables {
    redis_port     = 6380
    redis_username = "ignored"
  }

  assert {
    condition     = local.k8s_values_redis.redis.port == 6379
    error_message = "The in-cluster Valkey Service listens on 6379; an external port input must not override that."
  }

  assert {
    condition     = local.k8s_values_redis.redis.username == ""
    error_message = "The chart manages the in-cluster credential, so no username should be sent on the valkey path."
  }
}

# Chart 2.0 has a redis.tls key and computes QUEUE_BULL_REDIS_TLS from it
# (templates/_env.tpl), so the declaration travels as a chart value. An env entry
# of that name would fail the render (n8n.validateEnv), and the QUEUE_ prefix
# reservation keeps it out of both env inputs. Mirrored in the KEDA trigger's
# enableTLS, see the_keda_trigger_matches_the_external_endpoint.
run "declared_tls_reaches_the_pods_on_the_external_path" {
  command = plan

  variables {
    redis_backend                    = "external"
    redis_host                       = "redis.internal.example.com"
    redis_transit_encryption_enabled = true
  }

  assert {
    condition     = local.k8s_values_redis.redis.tls == true
    error_message = "redis_transit_encryption_enabled must reach the chart as redis.tls on the external path, or n8n dials a TLS endpoint in plaintext."
  }

  assert {
    condition = nonsensitive(!anytrue([
      for m in [local.n8n_env_shared, local.n8n_env_worker, local.n8n_env_task_runner] :
      contains(keys(m), "QUEUE_BULL_REDIS_TLS")
    ]))
    error_message = "QUEUE_BULL_REDIS_TLS must not also be an env entry: chart 2.0 computes it from redis.tls and fails the render on the duplicate."
  }
}

run "the_redis_timeout_threshold_is_absent_unless_set" {
  command = plan

  # Left unset the chart's own 10000 applies, so an existing release renders
  # byte-identically rather than picking up a value this module invented.
  assert {
    condition     = !can(local.k8s_values_redis.redis.timeout)
    error_message = "No timeout key should be rendered when n8n_redis_timeout_threshold is null."
  }
}

# ── Autoscaling bounds are the caller's ───────────────────────────────────────

run "the_main_deployment_never_scales_past_one_pod" {
  command = plan

  # n8n elects a leader among main pods only under multi-main, which is
  # licensed. A second main would be a second leader: duplicate schedule
  # triggers and two owners of the same waiting executions. Queue mode carries
  # the load instead, workers and webhook processors are the pools that scale.
  assert {
    condition = (
      local.k8s_values_hpa.hpa.main.enabled == false &&
      local.k8s_values_hpa.hpa.main.maxReplicas == 1 &&
      local.k8s_values_replicas.replicaCount == 1
    )
    error_message = "The main Deployment must stay at one replica with its HPA off: leader election among mains is a licensed feature."
  }

  # Session affinity exists to pin a browser to one main, and with one main there
  # is nothing to pin to. Chart 2.0 dropped ingress.sticky altogether (it sets no
  # controller annotations of its own), and its schema rejects the key, so it
  # must stay unrendered rather than rendered false.
  assert {
    condition     = !contains(keys(local.k8s_values_ingress.ingress), "sticky")
    error_message = "ingress.sticky was removed in chart 2.0 and fails its schema; there is only ever one main pod, so nothing needs pinning."
  }
}

# ── Volumes and logging ───────────────────────────────────────────────────────

run "extra_volumes_reach_the_chart" {
  command = plan

  variables {
    n8n_extra_volumes = [{
      name       = "ca-bundle"
      config_map = { name = "corporate-ca" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "ca-bundle"
      mount_path = "/etc/ssl/corporate"
      read_only  = true
    }]
  }

  # Translated from snake_case into the chart's camelCase in locals, and then
  # for a long time not rendered anywhere.
  assert {
    condition     = length(local.k8s_values_volumes.extraVolumes) == 1
    error_message = "n8n_extra_volumes must reach the chart's extraVolumes."
  }

  assert {
    condition     = local.k8s_values_volumes.extraVolumeMounts[0].mountPath == "/etc/ssl/corporate"
    error_message = "n8n_extra_volume_mounts must reach the chart's extraVolumeMounts."
  }
}

run "log_level_and_pool_size_reach_the_pods" {
  command = plan

  variables {
    n8n_log_level           = "debug"
    db_postgresdb_pool_size = 20
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_LOG_LEVEL", null) == "debug")
    error_message = "n8n_log_level must render N8N_LOG_LEVEL."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "DB_POSTGRESDB_POOL_SIZE", null) == "20")
    error_message = "db_postgresdb_pool_size must render DB_POSTGRESDB_POOL_SIZE."
  }
}

run "db_postgresdb_pool_size_rejects_a_fraction" {
  command = plan

  variables {
    db_postgresdb_pool_size = 20.5
  }

  expect_failures = [var.db_postgresdb_pool_size]
}

run "n8n_helm_timeout_rejects_a_fraction" {
  command = plan

  variables {
    n8n_helm_timeout = 600.5
  }

  expect_failures = [var.n8n_helm_timeout]
}

run "valkey_helm_timeout_defaults_to_600" {
  command = plan

  assert {
    condition     = alltrue([for r in helm_release.valkey : r.timeout == 600])
    error_message = "valkey_helm_timeout must default to 600, the same literal the Valkey helm_release hardcoded before this input existed."
  }
}

run "valkey_helm_timeout_reaches_the_release" {
  command = plan

  variables {
    valkey_helm_timeout = 1800
  }

  assert {
    condition     = alltrue([for r in helm_release.valkey : r.timeout == 1800])
    error_message = "valkey_helm_timeout must reach helm_release.valkey's timeout argument."
  }
}

run "valkey_helm_timeout_rejects_a_fraction" {
  command = plan

  variables {
    valkey_helm_timeout = 600.5
  }

  expect_failures = [var.valkey_helm_timeout]
}

run "valkey_helm_timeout_rejects_below_60" {
  command = plan

  variables {
    valkey_helm_timeout = 59
  }

  expect_failures = [var.valkey_helm_timeout]
}


# Database connection acquisition and health-check ping settings: the chart
# has no values path for any of the three, and DB_ is a module-managed
# prefix, so env.shared is the only door, and these variables are the
# only way to reach it.
run "db_connection_and_ping_settings_reach_the_pods" {
  command = plan

  variables {
    db_postgresdb_connection_timeout_ms = 30000
    db_ping_timeout_ms                  = 8000
    db_ping_interval_seconds            = 5
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "DB_POSTGRESDB_CONNECTION_TIMEOUT", null) == "30000")
    error_message = "db_postgresdb_connection_timeout_ms must render DB_POSTGRESDB_CONNECTION_TIMEOUT."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "DB_PING_TIMEOUT_MS", null) == "8000")
    error_message = "db_ping_timeout_ms must render DB_PING_TIMEOUT_MS."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "DB_PING_INTERVAL_SECONDS", null) == "5")
    error_message = "db_ping_interval_seconds must render DB_PING_INTERVAL_SECONDS."
  }
}

run "db_connection_and_ping_settings_stay_unset_by_default" {
  command = plan

  assert {
    condition = nonsensitive(length([
      for name in keys(local.n8n_env_shared) :
      name if contains(["DB_POSTGRESDB_CONNECTION_TIMEOUT", "DB_PING_TIMEOUT_MS", "DB_PING_INTERVAL_SECONDS"], name)
    ]) == 0)
    error_message = "With all three inputs left null, none of DB_POSTGRESDB_CONNECTION_TIMEOUT, DB_PING_TIMEOUT_MS or DB_PING_INTERVAL_SECONDS may render; n8n's own defaults must apply unstated."
  }
}

run "db_postgresdb_connection_timeout_ms_rejects_a_negative_value" {
  command = plan

  variables {
    db_postgresdb_connection_timeout_ms = -1
  }

  expect_failures = [var.db_postgresdb_connection_timeout_ms]
}

run "db_postgresdb_connection_timeout_ms_rejects_a_value_past_the_node_timer_ceiling" {
  command = plan

  variables {
    db_postgresdb_connection_timeout_ms = 2147483648
  }

  expect_failures = [var.db_postgresdb_connection_timeout_ms]
}

run "db_postgresdb_connection_timeout_ms_rejects_a_fraction" {
  command = plan

  variables {
    db_postgresdb_connection_timeout_ms = 1500.5
  }

  expect_failures = [var.db_postgresdb_connection_timeout_ms]
}

run "db_ping_timeout_ms_rejects_zero_and_below" {
  command = plan

  variables {
    db_ping_timeout_ms = 0
  }

  expect_failures = [var.db_ping_timeout_ms]
}

run "db_ping_interval_seconds_rejects_zero_and_below" {
  command = plan

  variables {
    db_ping_interval_seconds = 0
  }

  expect_failures = [var.db_ping_interval_seconds]
}

# DB_ is a module-managed prefix (n8n_managed_env_prefixes), so every name
# under it is already rejected generically; this proves the two new names
# specifically, not just the prefix mechanism in the abstract.
run "db_ping_timeout_ms_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "DB_PING_TIMEOUT_MS", value = "9000" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

run "db_postgresdb_connection_timeout_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "DB_POSTGRESDB_CONNECTION_TIMEOUT", value = "15000" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

# The module provisions no object storage and writes none of these names, so a
# caller pointing n8n at their own bucket is a supported configuration rather
# than a collision with something the module manages. This asserts the pair
# together: the names the module does own must still be rejected, or the
# guardrail has been widened into uselessness.
run "object_storage_env_is_accepted_and_managed_env_is_still_rejected" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_EXTERNAL_STORAGE_S3_HOST", value = "minio.example.com" },
      { name = "AWS_ACCESS_KEY_ID", value = "AKIAEXAMPLE" },
    ]
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_EXTERNAL_STORAGE_S3_HOST", null) == "minio.example.com")
    error_message = "Object-storage env must reach the chart: the module sets no S3 values of its own."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "AWS_ACCESS_KEY_ID", null) == "AKIAEXAMPLE")
    error_message = "AWS_* is not module-managed and must pass through to the pods."
  }
}

run "a_module_managed_env_name_is_still_rejected" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "DB_POSTGRESDB_HOST", value = "somewhere-else" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

# ── SMTP and telemetry ──────────────────────────────────────────────────────
# Both are opt-in: at the defaults neither family may appear in env.shared, so
# n8n's own behavior (no mail, telemetry on) stands untouched and unclaimed.

run "no_smtp_and_no_telemetry_env_at_the_defaults" {
  command = plan

  assert {
    condition = nonsensitive(length([
      for name in keys(local.n8n_env_shared) : name
      if startswith(name, "N8N_SMTP_") || name == "N8N_EMAIL_MODE" || name == "N8N_DIAGNOSTICS_ENABLED"
    ]) == 0)
    error_message = "With n8n_smtp and n8n_diagnostics_enabled unset, no SMTP or telemetry env var may be rendered; n8n's own defaults stand."
  }
}

run "smtp_renders_the_family_with_the_password_as_a_secret_ref" {
  command = plan

  variables {
    n8n_smtp = {
      host   = "mail.test.example.com"
      sender = "n8n <n8n@test.example.com>"
      user   = "n8n@test.example.com"
      password_secret_ref = {
        name = "smtp-credentials"
      }
    }
  }

  assert {
    condition = nonsensitive(alltrue([
      for pair in [
        ["N8N_EMAIL_MODE", "smtp"],
        ["N8N_SMTP_HOST", "mail.test.example.com"],
        ["N8N_SMTP_PORT", "465"],
        ["N8N_SMTP_SSL", "true"],
        ["N8N_SMTP_STARTTLS", "true"],
        ["N8N_SMTP_SENDER", "n8n <n8n@test.example.com>"],
        ["N8N_SMTP_USER", "n8n@test.example.com"],
      ] : lookup(local.n8n_env_shared, pair[0], null) == pair[1]
    ]))
    error_message = "Configuring n8n_smtp must render the full N8N_SMTP_* family with the object's values and the port/ssl/starttls defaults."
  }

  # The password is the one entry that must not be a value. Chart 2.0 puts a
  # reference in the container's explicit env list, so only this one key of the
  # Secret is read.
  assert {
    condition = nonsensitive(lookup(local.n8n_env_shared, "N8N_SMTP_PASS", null) == {
      secretKeyRef = {
        name = "smtp-credentials"
        key  = "password"
      }
    })
    error_message = "N8N_SMTP_PASS must be a secretKeyRef into the caller's Secret with the default key \"password\", never a literal value in the release."
  }
}

run "smtp_without_auth_renders_no_user_or_password_entry" {
  command = plan

  variables {
    n8n_smtp = {
      host   = "relay.test.example.com"
      sender = "n8n@test.example.com"
    }
  }

  assert {
    condition = nonsensitive(length([
      for name in keys(local.n8n_env_shared) : name
      if name == "N8N_SMTP_USER" || name == "N8N_SMTP_PASS"
    ]) == 0)
    error_message = "With no user and no password_secret_ref, neither N8N_SMTP_USER nor N8N_SMTP_PASS may render, for an unauthenticated relay."
  }
}

run "an_empty_smtp_host_is_rejected" {
  command = plan

  variables {
    n8n_smtp = {
      host   = ""
      sender = "n8n@test.example.com"
    }
  }

  expect_failures = [var.n8n_smtp]
}

run "telemetry_false_renders_the_off_switch" {
  command = plan

  variables {
    n8n_diagnostics_enabled = false
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_DIAGNOSTICS_ENABLED", null) == "false")
    error_message = "n8n_diagnostics_enabled = false must render N8N_DIAGNOSTICS_ENABLED=false to turn telemetry off."
  }
}

run "the_smtp_and_telemetry_names_cannot_ride_the_env_escape_hatch" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_SMTP_HOST", value = "evil.example.com" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_diagnostics_name_cannot_ride_the_env_escape_hatch" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_DIAGNOSTICS_ENABLED", value = "true" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

# The secretKeyRef form has to land in the same env.shared map as the plain one,
# because that map is the only place the chart reads caller env from. Asserting
# both in one run is the point: they are separate inputs merged separately, so a
# change that drops one would otherwise still pass the other's test.
run "secret_backed_env_renders_a_secretKeyRef_alongside_plain_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_ENABLED_MODULES", value = "instance-ai" },
    ]
    n8n_extra_env_from_secret = [
      {
        name        = "N8N_INSTANCE_AI_MODEL_API_KEY"
        secret_name = "ai-assistant-secrets"
        secret_key  = "anthropic-api-key"
      },
    ]
  }

  assert {
    condition = nonsensitive(lookup(local.n8n_env_shared, "N8N_INSTANCE_AI_MODEL_API_KEY", null) == {
      secretKeyRef = {
        name = "ai-assistant-secrets"
        key  = "anthropic-api-key"
      }
    })
    error_message = "n8n_extra_env_from_secret must render as a secretKeyRef reference in env.shared."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_ENABLED_MODULES", null) == "instance-ai")
    error_message = "Adding a secret-backed entry must not displace the plain n8n_extra_env entries."
  }
}

# A single [a-z0-9.-] character class accepts both of these. The API server
# does not, so the reference resolves to nothing and the pod sticks in
# CreateContainerConfigError long after Helm reported success - the exact
# failure this validation exists to move forward to plan time.
# The module hardcodes the path segments n8n serves and then publishes them:
# n8n_webhook_path_prefixes, the webhook Ingress in every split example, and
# the /rest in n8n_oauth_callback_url. Repointing one through n8n_extra_env
# leaves all three advertising a path n8n no longer answers on, and nothing
# reports a conflict - the Ingress simply routes to a 404.
run "repointing_a_path_segment_is_rejected" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_ENDPOINT_REST", value = "api" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

run "repointing_the_webhook_segment_is_rejected_too" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_ENDPOINT_WEBHOOK", value = "hooks" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

# N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS was reserved under a comment claiming
# the module sets it; nothing anywhere ever did, so the reservation only
# blocked a caller from setting it themselves.
run "the_settings_file_permissions_switch_is_settable_through_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS", value = "true" },
    ]
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS", null) == "true")
    error_message = "N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS must reach env.shared through n8n_extra_env; the module renders no typed input for it."
  }
}

# N8N_EXTERNAL_SECRETS_UPDATE_INTERVAL was reserved with nothing behind it;
# n8n_external_secrets_enabled covers the switch but not its refresh interval.
run "the_external_secrets_refresh_interval_is_settable_through_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_EXTERNAL_SECRETS_UPDATE_INTERVAL", value = "600" },
    ]
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_EXTERNAL_SECRETS_UPDATE_INTERVAL", null) == "600")
    error_message = "N8N_EXTERNAL_SECRETS_UPDATE_INTERVAL must reach env.shared through n8n_extra_env; the module renders no typed input for it."
  }
}

run "a_secret_name_with_an_empty_label_is_rejected" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [
      {
        name        = "SOME_KEY"
        secret_name = "a..b"
        secret_key  = "key"
      },
    ]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

run "a_secret_name_with_a_label_ending_in_a_hyphen_is_rejected" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [
      {
        name        = "SOME_KEY"
        secret_name = "a-.b"
        secret_key  = "key"
      },
    ]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

run "a_dotted_secret_name_is_still_accepted" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [
      {
        name        = "SOME_KEY"
        secret_name = "team-a.ai-secrets"
        secret_key  = "key"
      },
    ]
  }

  assert {
    condition     = nonsensitive(contains(keys(local.n8n_env_shared), "SOME_KEY"))
    error_message = "A valid multi-label secret_name must still reach env.shared."
  }
}

run "a_secret_name_with_an_overlong_label_is_rejected" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [
      {
        name        = "SOME_KEY"
        secret_name = join("", [for i in range(64) : "a"])
        secret_key  = "key"
      },
    ]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

run "a_secret_name_with_a_63_character_label_is_accepted" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [
      {
        name        = "SOME_KEY"
        secret_name = join("", [for i in range(63) : "a"])
        secret_key  = "key"
      },
    ]
  }

  assert {
    condition     = nonsensitive(contains(keys(local.n8n_env_shared), "SOME_KEY"))
    error_message = "A 63-character secret_name label must be accepted and reach env.shared."
  }
}

run "a_module_managed_env_name_is_rejected_in_the_secret_backed_input_too" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [
      {
        name        = "N8N_ENCRYPTION_KEY"
        secret_name = "my-secrets"
        secret_key  = "key"
      },
    ]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

# A name set in both inputs is not a Kubernetes error, which is exactly why it
# needs a plan-time one: the container keeps the last entry and discards the
# other without logging anything.
run "the_same_env_name_in_both_inputs_is_rejected" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_INSTANCE_AI_MODEL_API_KEY", value = "plaintext-by-mistake" },
    ]
    n8n_extra_env_from_secret = [
      {
        name        = "N8N_INSTANCE_AI_MODEL_API_KEY"
        secret_name = "ai-assistant-secrets"
        secret_key  = "anthropic-api-key"
      },
    ]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

# The chart's own webhook Ingress (templates/ingress-webhook.yaml) routes
# /webhook, /webhook-waiting, /form, /form-waiting and, since 1.16.0, /mcp.
# It has never routed n8n's Slack and Telegram human-in-the-loop callbacks,
# /webhook-waiting-slack and /webhook-waiting-telegram. Those are sibling
# paths rather than sub-paths of /webhook-waiting, so a Prefix rule on the
# latter does not match them: without the supplementary Ingress the clicks
# fell through to "/" and the main pods, which run with production webhooks
# disabled, answered 404.
run "the_supplementary_ingress_routes_what_the_chart_does_not" {
  command = plan

  variables {
    n8n_additional_domains = ["n8n-alt.example.com"]
  }

  assert {
    condition     = alltrue([for p in ["/webhook-waiting-slack", "/webhook-waiting-telegram"] : contains(output.n8n_webhook_path_prefixes, p)])
    error_message = "n8n_webhook_path_prefixes must advertise the Slack and Telegram HITL callbacks, or a create_ingress = false caller routes them to the main pods."
  }

  assert {
    condition     = length(kubernetes_ingress_v1.n8n_webhook_supplementary) == 1
    error_message = "Expected the supplementary webhook Ingress while the chart leaves prefixes unrouted."
  }

  assert {
    condition = alltrue([
      for rule in kubernetes_ingress_v1.n8n_webhook_supplementary[0].spec[0].rule :
      join(",", sort([for p in rule.http[0].path : p.path])) == "/webhook-waiting-slack,/webhook-waiting-telegram"
    ])
    error_message = "Every host on the supplementary Ingress must route exactly the two HITL callback paths, no trailing slash."
  }

  assert {
    condition = alltrue(flatten([
      for rule in kubernetes_ingress_v1.n8n_webhook_supplementary[0].spec[0].rule : [
        for p in rule.http[0].path : p.backend[0].service[0].name == "n8n-webhook-processor" && p.path_type == "Prefix"
      ]
    ]))
    error_message = "The HITL callbacks must reach the webhook processors with pathType Prefix."
  }

  assert {
    condition     = join(",", sort([for rule in kubernetes_ingress_v1.n8n_webhook_supplementary[0].spec[0].rule : rule.host])) == join(",", sort(local.k8s_ingress_hosts))
    error_message = "The supplementary Ingress must cover every host the chart's Ingresses route, additional domains included."
  }
}

# The chart's webhook Ingress routes the same five prefixes on every chart this
# module accepts (n8n_chart_routed_webhook_prefixes, a constant since chart 1.x
# support ended: it used to depend on the chart version, because /mcp reached the
# chart's own Ingress only in 1.16.0), so the supplementary Ingress routes exactly
# the two HITL callbacks whatever chart 2.x is pinned: a stable minor, a
# prerelease or a later major. Asserted for each of those, not just the default.
run "the_chart_routes_five_prefixes_and_the_supplementary_ingress_routes_the_rest" {
  command = plan

  assert {
    condition     = join(",", local.n8n_chart_routed_webhook_prefixes) == "/webhook,/webhook-waiting,/form,/form-waiting,/mcp"
    error_message = "The chart's own webhook Ingress routes /webhook, /webhook-waiting, /form, /form-waiting and /mcp, and nothing else."
  }

  assert {
    condition     = join(",", local.n8n_unrouted_webhook_prefixes) == "/webhook-waiting-slack,/webhook-waiting-telegram"
    error_message = "What the chart leaves unrouted is exactly the Slack and Telegram HITL callbacks."
  }

  assert {
    condition = alltrue([
      for rule in kubernetes_ingress_v1.n8n_webhook_supplementary[0].spec[0].rule :
      join(",", sort([for p in rule.http[0].path : p.path])) == "/webhook-waiting-slack,/webhook-waiting-telegram"
    ])
    error_message = "The supplementary Ingress must route only the two HITL callbacks: /mcp is the chart's own to route, and routing it twice splits one path across two Ingresses."
  }
}

run "the_supplementary_ingress_is_unchanged_on_a_later_chart_minor" {
  command = plan

  variables {
    n8n_chart_version = "2.1.0"
  }

  assert {
    condition = alltrue([
      for rule in kubernetes_ingress_v1.n8n_webhook_supplementary[0].spec[0].rule :
      join(",", sort([for p in rule.http[0].path : p.path])) == "/webhook-waiting-slack,/webhook-waiting-telegram"
    ])
    error_message = "A later chart 2.x minor must leave the supplementary Ingress on the two HITL callbacks."
  }
}

run "the_supplementary_ingress_is_unchanged_on_a_chart_2_x_prerelease" {
  command = plan

  variables {
    n8n_chart_version = "2.1.0-rc.1"
  }

  assert {
    condition = alltrue([
      for rule in kubernetes_ingress_v1.n8n_webhook_supplementary[0].spec[0].rule :
      join(",", sort([for p in rule.http[0].path : p.path])) == "/webhook-waiting-slack,/webhook-waiting-telegram"
    ])
    error_message = "A chart 2.x prerelease must leave the supplementary Ingress on the two HITL callbacks, exactly as a stable one does."
  }
}

run "no_supplementary_ingress_when_the_caller_owns_routing" {
  command = plan

  variables {
    create_ingress = false
  }

  assert {
    condition     = length(kubernetes_ingress_v1.n8n_webhook_supplementary) == 0
    error_message = "create_ingress = false must leave every Ingress to the caller."
  }
}



# ip is a Cilium-specific convenience: it renders io.cilium/lb-ipam-ips, which
# only Cilium LB-IPAM reads. On MetalLB or kube-vip a caller setting ip alone
# would get an annotation their allocator ignores and an arbitrary address, so
# annotations is the general form and must win where both are set.
run "a_non_cilium_allocator_can_pin_the_lan_address" {
  command = plan

  variables {
    cnpg_lan_expose = {
      enabled     = true
      annotations = { "metallb.universe.tf/loadBalancerIPs" = "10.0.0.50" }
    }
    metrics_lan_expose = {
      enabled = true
      ip      = "10.0.0.51"
      annotations = {
        "kube-vip.io/loadbalancerIPs" = "10.0.0.52"
        "io.cilium/lb-ipam-ips"       = "10.0.0.52"
      }
    }
  }

  assert {
    condition     = kubernetes_service_v1.cnpg_lan[0].metadata[0].annotations["metallb.universe.tf/loadBalancerIPs"] == "10.0.0.50"
    error_message = "A caller-supplied allocator annotation must reach the Service."
  }

  assert {
    condition     = !contains(keys(kubernetes_service_v1.cnpg_lan[0].metadata[0].annotations), "io.cilium/lb-ipam-ips")
    error_message = "No Cilium annotation should be invented when the caller set none and left ip empty."
  }

  # Both set: annotations is merged last, so it decides.
  assert {
    condition     = kubernetes_service_v1.n8n_main_metrics_lan[0].metadata[0].annotations["io.cilium/lb-ipam-ips"] == "10.0.0.52"
    error_message = "annotations must override the ip-derived Cilium key, not lose to it."
  }
}

# The proxy settings describe how the controller carries n8n's traffic and are
# unrelated to TLS. They lived inside the cluster-issuer branch, so a caller
# bringing their own certificate, or serving without one, as on a local cluster
# where no ACME issuer can validate the hostname, lost all three and inherited
# nginx's 1m body limit and 60s timeouts. Binary uploads then fail with 413 and
# long executions are cut off mid-request, neither pointing at TLS.
run "proxy_annotations_survive_an_empty_cluster_issuer" {
  command = plan

  variables {
    k8s_ingress_cluster_issuer = ""
  }

  assert {
    condition     = local.k8s_ingress_annotations["nginx.ingress.kubernetes.io/proxy-body-size"] == "32m"
    error_message = "The body-size limit must not depend on cert-manager being in use."
  }

  assert {
    condition = alltrue([
      local.k8s_ingress_annotations["nginx.ingress.kubernetes.io/proxy-read-timeout"] == "3600",
      local.k8s_ingress_annotations["nginx.ingress.kubernetes.io/proxy-send-timeout"] == "3600",
    ])
    error_message = "Both proxy timeouts must survive an empty cluster issuer."
  }

  assert {
    condition     = !contains(keys(local.k8s_ingress_annotations), "cert-manager.io/cluster-issuer")
    error_message = "An empty cluster issuer must still suppress the cert-manager annotation."
  }
}

# One input, two env names, and they are not the same setting: the chart
# renders TZ (process clock) from config.timezone, and no chart template
# renders GENERIC_TIMEZONE, which is the timezone Schedule Triggers fire in
# and whose n8n default is America/New_York. Emitted only when n8n_timezone
# is set away from this module's own literal default ("UTC"), so a caller
# who leaves it alone sees no render change; a caller who customizes it away
# from UTC without this entry would have every schedule fire on US Eastern
# while the log timestamps made the configuration look honored.
run "the_scheduler_timezone_stays_unset_at_the_default" {
  command = plan

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "GENERIC_TIMEZONE"))
    error_message = "GENERIC_TIMEZONE must not render at the default n8n_timezone (UTC), so this fix changes nothing for a caller who set nothing."
  }

  assert {
    condition     = local.k8s_values_config.config.timezone == "UTC"
    error_message = "config.timezone must still carry the default."
  }
}

run "a_timezone_override_moves_the_scheduler_timezone" {
  command = plan

  variables {
    n8n_timezone = "Europe/London"
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "GENERIC_TIMEZONE", null) == "Europe/London")
    error_message = "Overriding n8n_timezone must move GENERIC_TIMEZONE, or schedules fire in a different timezone than the one configured."
  }

  assert {
    condition     = local.k8s_values_config.config.timezone == "Europe/London"
    error_message = "The same input must move TZ too, through config.timezone: one input, two names, and they must not disagree."
  }
}

run "the_scheduler_timezone_cannot_ride_the_env_escape_hatch" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "GENERIC_TIMEZONE", value = "America/Chicago" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

# ── The webhook processor keeps an autoscaler on the KEDA path ────────────────
# The chart's own webhook HPA is skipped by chart 2.0 only where KEDA scales the
# webhook processors (keda.webhookProcessor.enabled), which this module leaves
# false on purpose: queue depth is the wrong signal for an HTTP ingest tier. So
# on the KEDA path the module creates the webhook HPA itself and switches the
# chart's off; the two must never both be on. Without the supplementary HPA,
# attesting KEDA left the webhook pool with no autoscaler at all: and nothing
# failed, which is why this is asserted rather than assumed.

run "attesting_keda_still_leaves_the_webhook_processor_an_autoscaler" {
  command = plan

  variables {
    k8s_keda_installed                                    = true
    n8n_webhook_hpa_min_replicas                          = 3
    n8n_webhook_hpa_max_replicas                          = 9
    n8n_webhook_hpa_cpu_threshold                         = 55
    n8n_webhook_hpa_scale_up_stabilization_window_seconds = 300
  }

  assert {
    condition     = length(kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor) == 1
    error_message = "k8s_keda_installed = true must create the supplementary webhook HPA: the chart suppresses its own whenever keda.enabled is true."
  }

  assert {
    condition = (
      kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor[0].spec[0].min_replicas == 3 &&
      kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor[0].spec[0].max_replicas == 9
    )
    error_message = "The supplementary webhook HPA must take its bounds from n8n_webhook_hpa_min_replicas / n8n_webhook_hpa_max_replicas."
  }

  assert {
    condition     = kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor[0].spec[0].scale_target_ref[0].name == local.n8n_webhook_service_name
    error_message = "The supplementary webhook HPA must target the webhook-processor Deployment."
  }

  # The window used to be a hardcoded 0 here, so the input worked on the
  # chart's own HPA and did nothing on the KEDA path: the one path
  # docs/troubleshooting.md tells callers to raise it on.
  assert {
    condition     = kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor[0].spec[0].behavior[0].scale_up[0].stabilization_window_seconds == 300
    error_message = "The supplementary webhook HPA must take its scale-up stabilization window from n8n_webhook_hpa_scale_up_stabilization_window_seconds, not a literal."
  }
}

run "webhook_hpa_stabilization_window_rejects_a_fraction" {
  command = plan

  variables {
    n8n_webhook_hpa_scale_up_stabilization_window_seconds = 300.5
  }

  expect_failures = [var.n8n_webhook_hpa_scale_up_stabilization_window_seconds]
}

# ── Pod network policy ────────────────────────────────────────────────────────
run "the_network_policy_is_off_by_default" {
  command = plan

  assert {
    condition     = local.k8s_values_final.networkPolicy.enabled == false
    error_message = "networkPolicy must default to off, matching the chart. It blocks plaintext http:// egress, which is a decision about the caller's workflows rather than one this module can make for them."
  }
}

run "the_network_policy_can_be_turned_on" {
  command = plan

  variables {
    n8n_network_policy_enabled = true
  }

  assert {
    condition     = local.k8s_values_final.networkPolicy.enabled == true
    error_message = "n8n_network_policy_enabled must reach the chart, or the input is accepted and discarded."
  }
}

# Both halves are module inputs, so the module can see the collision rather
# than leaving it to be discovered when the traces stop.
run "the_network_policy_warns_about_an_unreachable_otel_collector" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://otel-collector.observability.svc.cluster.local:4318"
  }

  expect_failures = [check.network_policy_blocks_the_otel_collector]
}

# A collector on 443 is reachable through the policy's own egress rule, so the
# warning must stay quiet: one that fires on a working configuration is one
# operators learn to ignore.
run "a_collector_on_443_draws_no_warning" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "https://otel.example.com"
  }

  assert {
    condition     = local.k8s_values_final.networkPolicy.enabled == true
    error_message = "The policy must still be rendered on this path."
  }
}

# The four cases below all reach their collector and must stay quiet. Each one
# is a port the policy permits, or traffic the policy never sees, and a warning
# that fires on a working configuration is one operators learn to ignore.

# Loopback never leaves the pod, so no NetworkPolicy applies to it. Writing the
# sidecar's address out explicitly has to behave the same as leaving the
# endpoint null and inheriting n8n's own localhost:4318.
run "an_explicit_loopback_collector_draws_no_warning" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://localhost:4318"
  }

  assert {
    condition     = local.n8n_otel_collector_reachable_under_network_policy
    error_message = "A collector on localhost is in the same pod, so the policy cannot block it."
  }
}

run "a_dotted_loopback_collector_draws_no_warning" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://127.0.0.1:4318"
  }

  assert {
    condition     = local.n8n_otel_collector_reachable_under_network_policy
    error_message = "127.0.0.0/8 is loopback for the same reason localhost is."
  }
}

# "127.something" is a hostname, not an address, and its A record can point at
# any host in the cluster. Only a numeric address is loopback.
run "a_hostname_beginning_with_127_is_still_warned_about" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://127.collector.example:4318"
  }

  expect_failures = [check.network_policy_blocks_the_otel_collector]
}

# ::1 has several spellings and they all name the same address.
run "an_expanded_ipv6_loopback_collector_draws_no_warning" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://[0:0:0:0:0:0:0:1]:4318"
  }

  assert {
    condition     = local.n8n_otel_endpoint_is_loopback
    error_message = "The expanded form of ::1 is the same loopback address as the compressed one."
  }
}

# The allowlist is not just 443. The chart writes an egress rule for the
# configured database port and another for the Redis port, both to any
# destination, so a collector sharing one of those ports is reachable. 5432 is
# an absurd port for a collector; it is here because the question under test is
# allowlist membership, not plausibility.
run "a_collector_on_the_database_port_draws_no_warning" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://otel.observability.svc.cluster.local:5432"
  }

  assert {
    condition     = contains(local.n8n_network_policy_allowed_ports, 5432)
    error_message = "The database port must be in the allowlist the check compares against."
  }

  assert {
    condition     = local.n8n_otel_collector_reachable_under_network_policy
    error_message = "A port the policy opens to every destination cannot make the collector unreachable."
  }
}

# The overlay is merged last, so a database.port set there is the port the chart
# writes into the policy. The allowlist has to move with it, or the check warns
# about the port the caller has replaced and stays quiet about the one in force.
run "an_overlay_moved_database_port_moves_the_allowlist" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://otel.observability.svc.cluster.local:6543"

    n8n_extra_helm_values = <<-YAML
      database:
        port: 6543
    YAML
  }

  assert {
    condition     = contains(local.n8n_network_policy_allowed_ports, 6543)
    error_message = "The overlay's database port is the one the rendered policy allows."
  }

  assert {
    condition     = !contains(local.n8n_network_policy_allowed_ports, 5432)
    error_message = "The port the overlay replaced is no longer in the rendered policy."
  }

  assert {
    condition     = local.n8n_otel_collector_reachable_under_network_policy
    error_message = "A collector on the overlay's database port is reachable."
  }
}

# redis.port takes the same route through the overlay, and the chart writes its
# own egress rule from it.
run "an_overlay_moved_redis_port_moves_the_allowlist" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://otel.observability.svc.cluster.local:6380"

    n8n_extra_helm_values = <<-YAML
      redis:
        port: 6380
    YAML
  }

  assert {
    condition     = contains(local.n8n_network_policy_allowed_ports, 6380)
    error_message = "The overlay's Redis port is the one the rendered policy allows."
  }

  assert {
    condition     = !contains(local.n8n_network_policy_allowed_ports, 6379)
    error_message = "The port the overlay replaced is no longer in the rendered policy."
  }

  assert {
    condition     = local.n8n_otel_collector_reachable_under_network_policy
    error_message = "A collector on the overlay's Redis port is reachable."
  }
}

# A bracketed IPv6 literal carries colons of its own, so the port is only the
# ":digits" after the closing bracket. With none, the scheme decides: this is
# https, so 443, which the policy allows.
run "a_bracketed_ipv6_collector_on_https_draws_no_warning" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "https://[2001:db8::1]"
  }

  assert {
    condition     = local.n8n_otel_endpoint_port == 443
    error_message = "An https:// URL with no explicit port is 443 whatever shape the host is."
  }

  assert {
    condition     = local.n8n_otel_collector_reachable_under_network_policy
    error_message = "The host's own colons must not be mistaken for a port separator."
  }
}

# The other half of the same widening: plain http with no port is 80, which the
# policy denies, and that must still warn.
run "a_plaintext_collector_on_the_default_port_is_warned_about" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://otel.observability.svc.cluster.local"
  }

  expect_failures = [check.network_policy_blocks_the_otel_collector]
}

# A null endpoint means n8n's own default of localhost:4318, which is a sidecar
# in the same pod, and same-pod traffic never passes a NetworkPolicy.
run "an_in_pod_collector_draws_no_warning" {
  command = plan

  variables {
    n8n_network_policy_enabled = true
    n8n_otel_enabled           = true
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_OTEL_EXPORTER_OTLP_ENDPOINT"))
    error_message = "A null endpoint must stay unrendered so n8n's own localhost default applies."
  }
}

run "raw_overlay_cannot_override_typed_image_tag" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      image:
        tag: "2.49.6"
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "raw_overlay_cannot_enable_task_runners_without_managed_token" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      taskRunners:
        enabled: true
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "raw_overlay_can_set_unmanaged_image_values" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      image:
        pullPolicy: Always
    YAML
  }

  assert {
    condition     = yamldecode(var.n8n_extra_helm_values).image.pullPolicy == "Always"
    error_message = "Unmanaged image values remain available through the raw overlay."
  }
}

# n8n_extra_helm_values is merged after this module's values and Helm gives the
# later file precedence, so the overlay decides whether the policy exists. The
# five merge outcomes are covered below. The chart defaults
# networkPolicy.enabled to false, so the two deletion rows mean no policy, the
# same answer as an explicit false.
run "an_overlay_that_enables_the_policy_is_warned_about_too" {
  command = plan

  variables {
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://otel-collector.observability:4318"
    n8n_extra_helm_values           = <<-YAML
      networkPolicy:
        enabled: true
    YAML
  }

  # n8n_network_policy_enabled is left at its default of false. Reading the
  # input alone would say nothing here, and the traces would stop silently.
  expect_failures = [check.network_policy_blocks_the_otel_collector]
}

run "an_overlay_that_disables_the_policy_silences_the_warning" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://otel-collector.observability:4318"
    n8n_extra_helm_values           = <<-YAML
      networkPolicy:
        enabled: false
    YAML
  }

  assert {
    condition     = !local.n8n_network_policy_rendered
    error_message = "The overlay wins over the input, so no policy is rendered and there is no collision to warn about."
  }
}

run "nulling_the_network_policy_key_falls_back_to_the_charts_own_false" {
  command = plan

  variables {
    n8n_network_policy_enabled = true
    n8n_extra_helm_values      = "networkPolicy: null"
  }

  assert {
    condition     = local.n8n_extra_deletes_network_policy && !local.n8n_network_policy_rendered
    error_message = "An explicit null is a deletion rather than an absence, and what is left is the chart's own networkPolicy.enabled of false."
  }
}

run "nulling_only_network_policy_enabled_is_told_apart_from_the_whole_key" {
  command = plan

  variables {
    n8n_network_policy_enabled = true
    # The sibling is arbitrary: the chart's networkPolicy block has other keys
    # beside `enabled` (the ingress and egress lists), but the module sets none of
    # them through this overlay. It is here to make the map non-empty, which is
    # what separates a nested deletion from a whole-key one.
    n8n_extra_helm_values = <<-YAML
      networkPolicy:
        enabled: null
        annotations: {}
    YAML
  }

  assert {
    condition     = local.n8n_extra_deletes_network_policy_enabled && !local.n8n_extra_deletes_network_policy
    error_message = "Nulling networkPolicy.enabled deletes only that key; the sibling survives the merge, so the whole-key deletion must stay false."
  }

  assert {
    condition     = !local.n8n_network_policy_rendered
    error_message = "Either deletion leaves networkPolicy.enabled unset, and the chart defaults it to false."
  }
}

run "an_overlay_declaring_the_key_without_enabled_keeps_the_module_value" {
  command = plan

  variables {
    n8n_network_policy_enabled      = true
    n8n_otel_enabled                = true
    n8n_otel_exporter_otlp_endpoint = "http://otel-collector.observability:4318"
    n8n_extra_helm_values           = <<-YAML
      networkPolicy:
        annotations: {}
    YAML
  }

  # A map merge leaves this module's enabled = true standing, so the collision
  # is still real and the check must still fire.
  expect_failures = [check.network_policy_blocks_the_otel_collector]
}

# ── The CNPG primary's disruption budget ──────────────────────────────────────
# CloudNativePG creates a PodDisruptionBudget over the primary unless told
# otherwise, and at cnpg_instances = 1 that is minAvailable = 1 over a single
# pod: allowedDisruptions 0, and the node hosting Postgres can never be
# drained. Found on a live cluster, after the chart's own main-pod PDB was
# disabled for the same reason.
run "the_cnpg_pdb_is_off_for_a_single_instance" {
  command = plan

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.enablePDB == false
    error_message = "A single-instance CNPG cluster must not carry a PodDisruptionBudget: minAvailable = 1 over one pod is allowedDisruptions 0, which blocks every drain of the node Postgres landed on."
  }
}

# With replicas the budget does what a budget is for, so the default flips.
run "the_cnpg_pdb_is_on_when_there_are_replicas_to_protect" {
  command = plan

  variables {
    cnpg_instances = 3
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.enablePDB == true
    error_message = "With replicas the PDB stops a second Postgres node being drained while the first is still catching up, which is worth keeping."
  }
}

run "cnpg_instances_rejects_a_fraction" {
  command = plan

  variables {
    cnpg_instances = 1.5
  }

  expect_failures = [var.cnpg_instances]
}

run "the_cnpg_pdb_can_be_forced_either_way" {
  command = plan

  variables {
    cnpg_instances   = 3
    cnpg_pdb_enabled = false
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.enablePDB == false
    error_message = "An explicit cnpg_pdb_enabled must override the instance-count default."
  }
}

# Forcing the budget on at one instance is the configuration the variable
# description calls out as the one that blocks drains, so it must not be
# reachable without a warning.
run "forcing_the_cnpg_pdb_on_at_one_instance_is_warned_about" {
  command = plan

  variables {
    cnpg_pdb_enabled = true
    cnpg_instances   = 1
  }

  expect_failures = [check.cnpg_pdb_blocks_the_postgres_node_drain]
}

run "forcing_the_cnpg_pdb_on_with_replicas_draws_no_warning" {
  command = plan

  variables {
    cnpg_pdb_enabled = true
    cnpg_instances   = 2
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.enablePDB == true
    error_message = "With a replica to protect the budget is the point, so an explicit true stands."
  }
}

# ── CNPG backup passthrough ───────────────────────────────────────────────────
# Null renders no backup stanza at all, which is what this Cluster has always
# been. The key must be absent rather than present-and-empty: the CNPG webhook
# rejects an empty backup block naming a field the caller never wrote.
run "the_cnpg_cluster_writes_no_backup_stanza_by_default" {
  command = plan

  assert {
    condition     = !contains(keys(yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec), "backup")
    error_message = "spec.backup must be omitted when cnpg_backup is null, not rendered empty."
  }
}

run "cnpg_backup_reaches_the_cluster_spec" {
  command = plan

  variables {
    # A system image, so check.cnpg_backup_needs_barman_in_the_image stays
    # quiet: this run tests the passthrough, not the image pairing, which has
    # runs of its own below.
    cnpg_postgres_image_tag = "16"

    cnpg_backup = {
      retentionPolicy = "30d"
      barmanObjectStore = {
        destinationPath = "s3://n8n-backups/"
        endpointURL     = "https://minio.example.com"
      }
    }
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.backup.retentionPolicy == "30d"
    error_message = "cnpg_backup must reach spec.backup, or a caller configures archiving that never happens and believes they have backups."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.backup.barmanObjectStore.destinationPath == "s3://n8n-backups/"
    error_message = "Nested keys must pass through verbatim; the input is a passthrough precisely so the caller's own CNPG spelling survives."
  }

  # The rest of the spec has to survive the merge that added the stanza.
  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.instances == var.cnpg_instances
    error_message = "Adding a backup stanza must not disturb the rest of the Cluster spec."
  }
}

run "cnpg_backup_rejects_an_empty_object" {
  command = plan

  variables {
    cnpg_backup = {}
  }

  expect_failures = [var.cnpg_backup]
}

# On the external path there is no Cluster for this to reach, and the caller has
# written a destination and a credentials Secret by then, so the configuration
# reads as done while nothing archives.
run "cnpg_backup_on_the_external_backend_is_warned_about" {
  command = plan

  variables {
    postgres_backend = "external"
    db_host          = "postgres.example.com"
    db_password      = "not-a-real-password"

    cnpg_backup = {
      barmanObjectStore = {
        destinationPath = "s3://n8n-backups/"
      }
    }
  }

  expect_failures = [check.cnpg_backup_needs_the_cnpg_backend]
}

# ── CNPG-I plugins ────────────────────────────────────────────────────────────
# The passthrough to spec.plugins, wired the same way cnpg_backup is and
# covered the same way: present when set, absent when not, malformed shapes
# named at plan, and silence on the external path warned about.
run "the_cnpg_cluster_writes_no_plugins_stanza_by_default" {
  command = plan

  assert {
    condition     = !contains(keys(yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec), "plugins")
    error_message = "With cnpg_plugins unset, the Cluster spec must carry no plugins key at all: an empty stanza claims plugins and names none."
  }
}

run "cnpg_plugins_reach_the_cluster_spec" {
  command = plan

  variables {
    cnpg_plugins = [
      {
        name          = "barman-cloud.cloudnative-pg.io"
        isWALArchiver = true
        parameters    = { barmanObjectName = "n8n-backup-store" }
      }
    ]
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.plugins[0].name == "barman-cloud.cloudnative-pg.io"
    error_message = "cnpg_plugins must be passed through to spec.plugins verbatim; the first entry's name did not survive the trip."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.plugins[0].isWALArchiver == true
    error_message = "The passthrough must not reshape entries: isWALArchiver is what makes the plugin the archive command's owner, and dropping it silently changes who archives."
  }
}

run "cnpg_plugins_reject_an_empty_list" {
  command = plan

  variables {
    cnpg_plugins = []
  }

  expect_failures = [var.cnpg_plugins]
}

run "cnpg_plugins_reject_an_entry_without_a_name" {
  command = plan

  variables {
    cnpg_plugins = [{ isWALArchiver = true }]
  }

  expect_failures = [var.cnpg_plugins]
}

# The truth-test companion to the run above: a name that is present but empty
# dispatches to nothing just as surely, and it is the case a can()-wrapped
# alltrue would wave through, because can() tests only that the expression
# evaluates.
run "cnpg_plugins_reject_an_entry_with_an_empty_name" {
  command = plan

  variables {
    cnpg_plugins = [{ name = "" }]
  }

  expect_failures = [var.cnpg_plugins]
}

# And the type companion: a bare number satisfies a length-of-tostring check
# and then renders as a numeric name the CNPG schema rejects at apply, so the
# validation compares against tostring() instead, which Terraform's == makes
# hold only for an actual string.
run "cnpg_plugins_reject_a_numeric_name" {
  command = plan

  variables {
    cnpg_plugins = [{ name = 123 }]
  }

  expect_failures = [var.cnpg_plugins]
}

run "cnpg_plugins_on_the_external_backend_are_warned_about" {
  command = plan

  variables {
    postgres_backend = "external"
    db_host          = "postgres.example.com"
    db_password      = "not-a-real-password"

    cnpg_plugins = [{ name = "barman-cloud.cloudnative-pg.io" }]
  }

  expect_failures = [check.cnpg_plugins_need_the_cnpg_backend]
}

# ── Barman binaries and the image type ───────────────────────────────────────
# The in-tree spec.backup path runs barman-cloud binaries inside the operand
# image, and only the deprecated bare-tag system images still carry them. The
# default tag now names a minimal image, so the pairing that silently archives
# nothing is one default away and worth a warning with both names in it.
run "cnpg_backup_on_a_minimal_image_is_warned_about" {
  command = plan

  variables {
    cnpg_backup = {
      barmanObjectStore = {
        destinationPath = "s3://n8n-backups/"
      }
    }
  }

  expect_failures = [check.cnpg_backup_needs_barman_in_the_image]
}

run "cnpg_backup_on_a_system_image_draws_no_barman_warning" {
  command = plan

  variables {
    cnpg_postgres_image_tag = "16"

    cnpg_backup = {
      barmanObjectStore = {
        destinationPath = "s3://n8n-backups/"
      }
    }
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.backup.barmanObjectStore.destinationPath == "s3://n8n-backups/"
    error_message = "A bare-tag system image carries the barman-cloud binaries, so the in-tree backup on it is a working configuration and must pass without a warning."
  }
}

# The barman warning is about barmanObjectStore, not about spec.backup as a
# whole: a backup stanza carrying only volumeSnapshot settings runs no
# barman-cloud, so it is fine on the minimal default and must stay quiet.
run "cnpg_backup_of_snapshots_only_draws_no_barman_warning" {
  command = plan

  variables {
    cnpg_backup = {
      volumeSnapshot = {
        className = "csi-snapclass"
      }
    }
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.backup.volumeSnapshot.className == "csi-snapclass"
    error_message = "A snapshots-only backup stanza must pass through and draw no barman warning: nothing in it runs inside the operand image."
  }
}

# Both halves of the archive command claimed at once: barmanObjectStore in
# spec.backup and a plugin declaring isWALArchiver. The image is pinned to a
# system tag so the image-pairing check stays quiet and the only expected
# failure is the conflict itself.
run "cnpg_backup_with_a_wal_archiving_plugin_is_warned_about" {
  command = plan

  variables {
    cnpg_postgres_image_tag = "16"

    cnpg_backup = {
      barmanObjectStore = {
        destinationPath = "s3://n8n-backups/"
      }
    }

    cnpg_plugins = [
      {
        name          = "barman-cloud.cloudnative-pg.io"
        isWALArchiver = true
        parameters    = { barmanObjectName = "n8n-backup-store" }
      }
    ]
  }

  expect_failures = [check.cnpg_backup_and_a_wal_archiving_plugin_conflict]
}

# The same pairing without the archiver claim conflicts with nothing: a
# plugin that is not a WAL archiver shares the cluster with the in-tree
# backup fine.
run "cnpg_backup_with_a_non_archiving_plugin_draws_no_conflict" {
  command = plan

  variables {
    cnpg_postgres_image_tag = "16"

    cnpg_backup = {
      barmanObjectStore = {
        destinationPath = "s3://n8n-backups/"
      }
    }

    cnpg_plugins = [{ name = "some-other-plugin.example.io" }]
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.plugins[0].name == "some-other-plugin.example.io"
    error_message = "A plugin without isWALArchiver claims nothing the in-tree backup owns, so the combination must plan clean."
  }
}

run "the_default_image_tag_is_a_supported_upstream_spelling" {
  command = plan

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.imageName == "ghcr.io/cloudnative-pg/postgresql:18-minimal-trixie"
    error_message = "The default tag must be the qualified rolling major (18-minimal-trixie), not the deprecated bare spelling; got ${yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.imageName}."
  }
}


# ── The Valkey release cleans up after a failed release ───────────────────────
# A release that exceeds its timeout without atomic stays in the cluster while
# Terraform records no state for it, so every later apply fails with "cannot
# re-use a name that is still in use" until someone runs helm uninstall by
# hand. The n8n release was given the pair after exactly that happened, and has
# since been taken back out of it by default (n8n_helm_atomic, see its own runs
# below): a rollback restores objects but not a migrated database. The Valkey
# release holds a queue, not that database, so it keeps its pair, and it is the
# worse half to diagnose without it, since the n8n release then waits on a queue
# that never arrives and reports its own timeout instead.
#
# The two flags are asserted separately because they cover different
# operations: atomic is what purges a failed install, and cleanup_on_fail is
# upgrade-only. Getting that backwards is how the install-side guard gets
# dropped while the suite stays green.
run "the_valkey_release_cleans_up_after_a_failed_release" {
  command = plan

  # helm_release.valkey is count-gated on this, and an empty list makes
  # alltrue() below return true. Pinning the backend is what keeps the two
  # Valkey assertions from passing on a release that was never planned - it
  # is the default today, but a default is not a guarantee, and the failure
  # mode of getting this wrong is a green suite asserting nothing.
  variables {
    redis_backend = "valkey"
  }

  assert {
    condition     = length(helm_release.valkey) == 1
    error_message = "The Valkey release must be planned on the valkey backend, or the two assertions below check nothing."
  }

  assert {
    condition     = alltrue([for r in helm_release.valkey : r.atomic])
    error_message = "helm_release.valkey must be atomic: without it a timed-out install strands a release Terraform has no state for, and every later apply fails on the name still being in use."
  }

  assert {
    condition     = alltrue([for r in helm_release.valkey : r.cleanup_on_fail])
    error_message = "helm_release.valkey must set cleanup_on_fail, or a failed upgrade leaves behind the resources it created for a revision that was then rolled back."
  }
}

# F-006: the Helm provider resolves an https:// repository through its
# index.yaml, which needs the repository and the bare chart name as separate
# arguments; an oci:// reference carries the path in the chart argument
# instead. Only the oci:// shape was ever built, so an https:// mirror
# rendered an unresolvable reference no index-backed repository serves.
run "the_oci_chart_repository_keeps_its_own_shape" {
  command = plan

  assert {
    condition     = helm_release.n8n.repository == null && helm_release.n8n.chart == "${var.n8n_chart_repository}/n8n"
    error_message = "The default oci:// repository must render with a null repository argument and the full oci:// path folded into chart, exactly as before."
  }
}

run "an_https_chart_repository_resolves_through_its_index" {
  command = plan

  variables {
    n8n_chart_repository = "https://community-charts.github.io/helm-charts"
  }

  assert {
    condition     = helm_release.n8n.repository == "https://community-charts.github.io/helm-charts" && helm_release.n8n.chart == "n8n"
    error_message = "An https:// repository must render with the repository argument set and chart as the bare name, the same shape helm_release.valkey already uses; the oci:// shape renders no index this provider can resolve."
  }
}

# F-049: both chart repositories reject a trailing slash. The module appends
# /n8n to an OCI repository itself, so a mirror pasted with a slash would
# render a double-slash reference.
run "n8n_chart_repository_rejects_a_trailing_slash" {
  command = plan

  variables {
    n8n_chart_repository = "oci://ghcr.io/n8n-io/n8n-helm-chart/"
  }

  expect_failures = [var.n8n_chart_repository]
}

run "valkey_chart_repository_rejects_a_trailing_slash" {
  command = plan

  variables {
    valkey_chart_repository = "https://valkey-io.github.io/valkey-helm/"
  }

  expect_failures = [var.valkey_chart_repository]
}

# F-050: valkey_chart_version takes n8n_chart_version's exact-SemVer rule.
run "valkey_chart_version_rejects_a_range" {
  command = plan

  variables {
    valkey_chart_version = "~> 0.12.0"
  }

  expect_failures = [var.valkey_chart_version]
}

# redis_valkey.tf renders only the 1.0.0 values shape (persistence/
# extraConfig); a 0.x chart refuses that shape outright, so a pin below
# 1.0.0 must fail the plan rather than silently dropping
# valkey_storage_size/valkey_storage_class/valkey_append_only_enabled.
run "valkey_chart_version_rejects_a_pre_1_0_release" {
  command = plan

  variables {
    valkey_chart_version = "0.12.0"
  }

  expect_failures = [var.valkey_chart_version]
}

# ── The namespace gets long enough to finish deleting ─────────────────────────
# Deleting this namespace waits on a CNPG Cluster tearing down and PVCs whose
# provisioner has to detach real volumes, which ran past the 2m this used to
# allow. The destroy then reported "context deadline exceeded" for a deletion
# that completed on its own minutes later, leaving a namespace in state that
# no longer existed. Pinned because the failure only shows up on a real
# destroy, which no test performs.
run "the_namespace_delete_timeout_outlasts_a_real_teardown" {
  command = plan

  # kubernetes_namespace_v1.n8n is count-gated on this, and alltrue() over an
  # empty list returns true. Pinned for the same reason the Valkey run above
  # pins redis_backend: it is the default today, but a default is not a
  # guarantee.
  variables {
    create_namespace = true
  }

  assert {
    condition     = alltrue([for n in kubernetes_namespace_v1.n8n : n.timeouts.delete == "10m"])
    error_message = "kubernetes_namespace_v1.n8n must allow 10m to delete. Shorter, and a destroy that is merely waiting on storage reclaim fails while the namespace goes on to delete successfully, which reads as a broken destroy against a cluster that is already clean."
  }
}

# ── Proxy hops ────────────────────────────────────────────────────────────────
# The count was a literal 1 gated on create_ingress, so a caller running their
# own routing got no N8N_PROXY_HOPS at all and n8n attributed every request to
# the ingress controller's own address. Both split-ingress examples worked
# around that through n8n_extra_env, which is the escape hatch doing a typed
# input's job.
run "proxy_hops_are_rendered_on_both_routing_paths" {
  command = plan

  # With the module's own Ingress the chart computes N8N_PROXY_HOPS = 1 on main
  # and the webhook processors, so the input travels through chartEnvOverrides
  # and, for the workers, env.worker; the placement runs below cover where it
  # goes in every topology. This one pins that the default value reaches the
  # pods at all.
  assert {
    condition     = local.k8s_values_final.chartEnvOverrides.shared.N8N_PROXY_HOPS == "1" && local.n8n_env_worker["N8N_PROXY_HOPS"] == "1"
    error_message = "N8N_PROXY_HOPS must render from n8n_proxy_hops when the module owns the Ingress."
  }
}

run "proxy_hops_reach_a_caller_owned_ingress_too" {
  command = plan

  variables {
    create_ingress = false
    n8n_proxy_hops = 2
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_PROXY_HOPS", null) == "2")
    error_message = "N8N_PROXY_HOPS must render with create_ingress = false. A caller running their own routing is behind a proxy just the same, and emitting nothing there makes n8n read the ingress controller as the client for every request."
  }
}

# The module writes this name, so a second entry of the same name from the
# escape hatch is the duplicate that fails every later helm upgrade's
# strategic merge patch, rollback included.
run "proxy_hops_are_reserved_against_the_env_escape_hatch" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "N8N_PROXY_HOPS", value = "3" }]
  }

  expect_failures = [var.n8n_extra_env]
}

# ── One payload limit, two consumers ───────────────────────────────────────────
# F-060/F-079: n8n_payload_size_max is null by default, which leaves n8n's own
# 16 MiB unset and the Ingress proxy-body-size annotation at its original
# literal (32m) exactly as today. Setting it derives both N8N_PAYLOAD_SIZE_MAX
# and the annotation from the same value plus 2 MiB of multipart-framing
# headroom, so the proxy and n8n cannot be made to disagree once either one is
# tuned. ingress_proxy_body_size mirrors the same derivation for
# create_ingress = false callers.

run "payload_size_max_null_leaves_todays_defaults_untouched" {
  command = plan

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_PAYLOAD_SIZE_MAX"))
    error_message = "With n8n_payload_size_max left null, N8N_PAYLOAD_SIZE_MAX must not be rendered, so n8n keeps its own 16 MiB default unset."
  }

  assert {
    condition     = local.k8s_ingress_annotations["nginx.ingress.kubernetes.io/proxy-body-size"] == "32m"
    error_message = "With n8n_payload_size_max left null, the proxy-body-size annotation must stay at its original literal."
  }

  assert {
    condition     = output.ingress_proxy_body_size == "32m"
    error_message = "ingress_proxy_body_size must mirror the same literal while the input is unset."
  }
}

run "setting_the_payload_limit_moves_both_consumers_together" {
  command = plan

  variables {
    n8n_payload_size_max = 30
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_PAYLOAD_SIZE_MAX", null) == "30")
    error_message = "Setting n8n_payload_size_max must render N8N_PAYLOAD_SIZE_MAX on every pod type."
  }

  assert {
    condition     = local.k8s_ingress_annotations["nginx.ingress.kubernetes.io/proxy-body-size"] == "32m"
    error_message = "The proxy annotation must derive from the same input, with the 2 MiB headroom (30 + 2)."
  }

  assert {
    condition     = output.ingress_proxy_body_size == local.k8s_ingress_annotations["nginx.ingress.kubernetes.io/proxy-body-size"]
    error_message = "The exported body size must always equal the module's own rendered annotation, so a caller-owned Ingress cannot drift from it."
  }
}

run "payload_size_max_rejects_a_fraction" {
  command = plan

  variables {
    n8n_payload_size_max = 16.5
  }

  expect_failures = [var.n8n_payload_size_max]
}

run "payload_size_max_rejects_zero" {
  command = plan

  variables {
    n8n_payload_size_max = 0
  }

  expect_failures = [var.n8n_payload_size_max]
}

run "proxy_hops_reject_a_count_that_is_not_a_hop" {
  command = plan

  variables {
    n8n_proxy_hops = 1.5
  }

  expect_failures = [var.n8n_proxy_hops]
}

# Zero hops is legitimate, but only with nothing in front of the pods. Behind
# an Ingress the connecting address is always the controller's, so trusting no
# forwarded header makes every request look like it came from one host.
# create_ingress is only half the answer: n8n_extra_helm_values is merged last
# and decides whether an Ingress is really rendered, so the check reads the
# effective value and the five merge outcomes are each covered below.
run "zero_hops_behind_the_modules_own_ingress_is_caught" {
  command = plan

  variables {
    create_ingress = true
    n8n_proxy_hops = 0
  }

  expect_failures = [check.an_ingress_in_front_means_at_least_one_proxy_hop]
}

run "zero_hops_with_nothing_in_front_is_allowed" {
  command = plan

  variables {
    create_ingress = false
    n8n_proxy_hops = 0
  }

  assert {
    condition     = !local.n8n_ingress_rendered
    error_message = "With create_ingress = false and no overlay, no Ingress is rendered, so zero hops is the honest answer and the check must stay quiet."
  }
}

# The overlay can add the Ingress the module did not create. create_ingress is
# false here, so a check reading the input alone would say nothing.
run "an_overlay_that_adds_an_ingress_is_caught_too" {
  command = plan

  variables {
    create_ingress        = false
    n8n_proxy_hops        = 0
    n8n_extra_helm_values = <<-YAML
      ingress:
        enabled: true
    YAML
  }

  expect_failures = [check.an_ingress_in_front_means_at_least_one_proxy_hop]
}

# And it can remove the one the module did create, which is the false-positive
# direction: create_ingress is true, so a check reading the input alone would
# fire on a deployment that has no Ingress at all.
run "an_overlay_that_removes_the_ingress_silences_the_check" {
  command = plan

  variables {
    create_ingress        = true
    n8n_proxy_hops        = 0
    n8n_extra_helm_values = <<-YAML
      ingress:
        enabled: false
    YAML
  }

  assert {
    condition     = !local.n8n_ingress_rendered
    error_message = "An overlay setting ingress.enabled false wins over create_ingress, so nothing is in front of the pods and zero hops is correct."
  }
}

# Both deletion shapes. Helm treats an explicit null as a deletion rather than
# an absence, and what is left is the chart's own ingress.enabled, which is
# false. So a deleted key means no Ingress, the same as an explicit false.
run "nulling_the_ingress_key_falls_back_to_the_charts_own_false" {
  command = plan

  variables {
    create_ingress        = true
    n8n_proxy_hops        = 0
    n8n_extra_helm_values = "ingress: null"
  }

  assert {
    condition     = local.n8n_extra_deletes_ingress && !local.n8n_ingress_rendered
    error_message = "ingress: null deletes the module's whole block, leaving the chart's own default of false."
  }
}

run "nulling_only_ingress_enabled_is_told_apart_from_the_whole_key" {
  command = plan

  variables {
    create_ingress        = true
    n8n_proxy_hops        = 0
    n8n_extra_helm_values = <<-YAML
      ingress:
        enabled: null
        className: nginx
    YAML
  }

  assert {
    condition     = local.n8n_extra_deletes_ingress_enabled && !local.n8n_extra_deletes_ingress
    error_message = "Nulling ingress.enabled deletes only that key; the sibling className survives the merge, so the whole-key deletion must stay false."
  }

  assert {
    condition     = !local.n8n_ingress_rendered
    error_message = "Either deletion leaves ingress.enabled unset, and the chart defaults it to false."
  }
}

# The two merge rows, where the module's value has to survive untouched.
run "an_overlay_declaring_ingress_without_enabled_keeps_the_module_value" {
  command = plan

  variables {
    create_ingress        = true
    n8n_proxy_hops        = 0
    n8n_extra_helm_values = <<-YAML
      ingress:
        className: nginx
    YAML
  }

  expect_failures = [check.an_ingress_in_front_means_at_least_one_proxy_hop]
}

# ── A worker floor of zero: KEDA scale-to-zero ────────────────────────────────
# The chart gates both the worker Deployment and the worker ScaledObject on
# `gt (int workerReplicaCount) 0`. Passing the raw floor through as
# queueMode.workerReplicaCount used to render neither at 0, which is why the
# input once required 1 or more. queueMode.workerReplicaCount is now
# local.n8n_worker_replica_count, floored at 1, while keda.worker.minReplicaCount
# keeps the caller's raw floor, so KEDA itself scales the Deployment to zero.
# Accepted only on the KEDA path: the CPU HPA the chart uses otherwise cannot
# scale to zero.
run "keda_worker_floor_of_zero_is_accepted_and_floors_the_chart_count_at_one" {
  command = plan

  variables {
    n8n_worker_keda_min_replicas = 0
    k8s_keda_installed           = true
  }

  assert {
    condition     = local.n8n_worker_replica_count == 1 && local.k8s_values_final.queueMode.workerReplicaCount == 1
    error_message = "queueMode.workerReplicaCount must stay 1 at a KEDA floor of 0, or the chart renders no worker Deployment and no ScaledObject."
  }

  assert {
    condition     = local.k8s_values_keda.keda.worker.minReplicaCount == 0
    error_message = "keda.worker.minReplicaCount must carry the raw floor of 0 so KEDA scales the worker Deployment to zero."
  }

  # The chart's schema rejects hpa.worker.minReplicas below 1 even with the HPA
  # disabled, so it follows the floored count rather than the raw floor.
  assert {
    condition     = local.k8s_values_final.hpa.worker.minReplicas == 1 && local.k8s_values_final.hpa.worker.enabled == false
    error_message = "hpa.worker.minReplicas must stay 1 at a KEDA floor of 0: the chart's schema rejects 0."
  }
}

run "worker_replica_count_tracks_the_floor_above_one" {
  command = plan

  variables {
    n8n_worker_keda_min_replicas = 5
    n8n_worker_keda_max_replicas = 10
  }

  assert {
    condition     = local.n8n_worker_replica_count == 5 && local.k8s_values_final.queueMode.workerReplicaCount == 5
    error_message = "queueMode.workerReplicaCount must equal the floor when it is 1 or more."
  }
}

# An HPA cannot scale to zero (the API server rejects minReplicas 0), so a
# floor of 0 without KEDA would fail at apply. Rejected at plan instead.
run "a_worker_floor_of_zero_is_rejected_without_keda" {
  command = plan

  variables {
    n8n_worker_keda_min_replicas = 0
  }

  expect_failures = [var.n8n_worker_keda_min_replicas]
}

run "a_negative_worker_floor_is_rejected" {
  command = plan

  variables {
    n8n_worker_keda_min_replicas = -1
    k8s_keda_installed           = true
  }

  expect_failures = [var.n8n_worker_keda_min_replicas]
}

run "the_default_worker_floor_keeps_a_pool_that_can_be_scaled" {
  command = plan

  assert {
    condition     = var.n8n_worker_keda_min_replicas == 1 && local.k8s_values_final.queueMode.workerReplicaCount == 1
    error_message = "The default worker floor must stay 1 and render a worker Deployment."
  }
}

# ── Worker KEDA pause ─────────────────────────────────────────────────────────
# keda.worker.pause / pausedReplicaCount. Asserted on local.k8s_values_keda,
# the map k8s_values_final merges in; tests/scripts/check-n8n-chart.sh renders
# the real chart with it.
run "worker_keda_pause_defaults_off_and_renders_nothing_new" {
  command = plan

  variables {
    k8s_keda_installed = true
  }

  assert {
    condition     = var.n8n_worker_keda_pause == false && var.n8n_worker_keda_paused_replica_count == null
    error_message = "Worker KEDA autoscaling must not be paused by default, with no held replica count."
  }

  # An always-present `pause: false` would change the Helm values string, a
  # Helm upgrade every existing release would see for a feature it never uses.
  assert {
    condition     = length(local.k8s_values_keda_worker_pause) == 0 && !contains(keys(local.k8s_values_keda.keda.worker), "pause") && !contains(keys(local.k8s_values_keda.keda.worker), "pausedReplicaCount")
    error_message = "With pause off, no pause keys may reach keda.worker."
  }
}

run "worker_keda_pause_without_count_renders_only_pause" {
  command = plan

  variables {
    k8s_keda_installed    = true
    n8n_worker_keda_pause = true
  }

  assert {
    condition     = local.k8s_values_keda.keda.worker.pause == true && !contains(keys(local.k8s_values_keda.keda.worker), "pausedReplicaCount")
    error_message = "Pause without a held count must render only pause = true, leaving pausedReplicaCount at the chart's null default."
  }

  assert {
    condition     = local.k8s_values_keda.keda.worker.minReplicaCount == 1 && local.k8s_values_keda.keda.worker.maxReplicaCount == 10 && length(local.k8s_values_keda.keda.worker.triggers) == 2
    error_message = "Merging the pause keys must leave the rest of keda.worker untouched."
  }
}

run "worker_keda_pause_with_a_count_renders_both_keys" {
  command = plan

  variables {
    k8s_keda_installed                   = true
    n8n_worker_keda_pause                = true
    n8n_worker_keda_paused_replica_count = 2
  }

  assert {
    condition     = local.k8s_values_keda.keda.worker.pause == true && local.k8s_values_keda.keda.worker.pausedReplicaCount == 2
    error_message = "keda.worker.pause and pausedReplicaCount must reach the chart values."
  }
}

run "worker_keda_pause_accepts_a_zero_hold_count" {
  command = plan

  variables {
    k8s_keda_installed                   = true
    n8n_worker_keda_pause                = true
    n8n_worker_keda_paused_replica_count = 0
  }

  # Zero must survive as a real value, not be dropped as falsy or unset.
  assert {
    condition     = local.k8s_values_keda.keda.worker.pausedReplicaCount == 0
    error_message = "A held count of 0 must reach keda.worker as pausedReplicaCount = 0."
  }
}

run "worker_keda_pause_is_allowed_at_a_worker_floor_of_zero" {
  command = plan

  variables {
    k8s_keda_installed           = true
    n8n_worker_keda_min_replicas = 0
    n8n_worker_keda_pause        = true
  }

  assert {
    condition     = local.k8s_values_keda.keda.worker.pause == true && local.k8s_values_final.queueMode.workerReplicaCount == 1
    error_message = "Pause must still render at a floor of 0, where the worker ScaledObject still exists."
  }
}

run "worker_keda_paused_replica_count_rejects_negative" {
  command = plan

  variables {
    k8s_keda_installed                   = true
    n8n_worker_keda_pause                = true
    n8n_worker_keda_paused_replica_count = -1
  }

  expect_failures = [var.n8n_worker_keda_paused_replica_count]
}

run "worker_keda_paused_replica_count_rejects_fractional" {
  command = plan

  variables {
    k8s_keda_installed                   = true
    n8n_worker_keda_pause                = true
    n8n_worker_keda_paused_replica_count = 1.5
  }

  expect_failures = [var.n8n_worker_keda_paused_replica_count]
}

run "worker_keda_paused_replica_count_warns_when_inert" {
  command = plan

  variables {
    k8s_keda_installed                   = true
    n8n_worker_keda_paused_replica_count = 2
  }

  assert {
    condition     = length(local.k8s_values_keda_worker_pause) == 0
    error_message = "A held count without pause must not reach the chart: it only renders while paused."
  }

  expect_failures = [check.worker_keda_paused_replica_count_requires_pause]
}

run "worker_keda_pause_warns_without_keda" {
  command = plan

  variables {
    n8n_worker_keda_pause = true
  }

  assert {
    condition     = length(local.k8s_values_keda) == 0
    error_message = "Pause without KEDA must not render a KEDA ScaledObject."
  }

  expect_failures = [check.worker_keda_pause_requires_keda]
}

# ── Paused count in the capacity and connection-budget models ────────────────
# While paused, KEDA holds workers at n8n_worker_keda_paused_replica_count,
# which can exceed n8n_worker_keda_max_replicas. Both models take the larger of
# the two (local.n8n_worker_modeled_max_replicas). At the defaults the CPU peak
# is 10400m (worker 10 x 700m, and no runner sidecar on main) and the
# connection peak 190 (10 x (1 + 10 + 8)).
run "capacity_model_counts_a_paused_count_above_the_worker_max" {
  command = plan

  variables {
    k8s_keda_installed                   = true
    n8n_worker_keda_pause                = true
    n8n_worker_keda_paused_replica_count = 25
  }

  assert {
    condition     = local.n8n_worker_modeled_max_replicas == 25 && local.n8n_peak_cpu_request_millis == 20900
    error_message = "A paused count of 25 above the worker max of 10 must be modeled in the CPU peak (10400m + 15 x 700m = 20900m), got worker ${local.n8n_worker_modeled_max_replicas} and ${local.n8n_peak_cpu_request_millis}m."
  }
}

run "capacity_model_keeps_the_worker_max_when_the_paused_count_is_below_it" {
  command = plan

  variables {
    k8s_keda_installed                   = true
    n8n_worker_keda_pause                = true
    n8n_worker_keda_paused_replica_count = 2
  }

  assert {
    condition     = local.n8n_worker_modeled_max_replicas == 10 && local.n8n_peak_cpu_request_millis == 10400
    error_message = "A paused count below the worker max must not lower the modeled ceiling: the model is max(maximum, paused count)."
  }
}

run "capacity_model_keeps_the_worker_max_when_pause_has_no_count" {
  command = plan

  variables {
    k8s_keda_installed    = true
    n8n_worker_keda_pause = true
  }

  assert {
    condition     = local.n8n_worker_modeled_max_replicas == 10 && local.n8n_peak_cpu_request_millis == 10400
    error_message = "Pausing without a count freezes workers at their current count, assumed within the maximum: the worker term stays at 10."
  }
}

run "capacity_model_ignores_a_paused_count_while_pause_is_off" {
  command = plan

  variables {
    k8s_keda_installed                   = true
    n8n_worker_keda_paused_replica_count = 25
  }

  assert {
    condition     = local.n8n_worker_modeled_max_replicas == 10 && local.n8n_peak_cpu_request_millis == 10400
    error_message = "A paused count while pause is off is inert and must not reach the CPU peak."
  }

  expect_failures = [check.worker_keda_paused_replica_count_requires_pause]
}

run "capacity_model_ignores_a_paused_count_without_keda" {
  command = plan

  variables {
    n8n_worker_keda_pause                = true
    n8n_worker_keda_paused_replica_count = 25
  }

  assert {
    condition     = local.n8n_worker_modeled_max_replicas == 10
    error_message = "Without KEDA no ScaledObject carries the pause, so the paused count must not be modeled."
  }

  expect_failures = [check.worker_keda_pause_requires_keda]
}

# Defaults alone fit (190 of 200), so the warning can only come from the
# paused count: 10 x (1 + 15 + 8) = 240. A model that kept counting only the
# worker maximum would stay silent and fail this run.
run "connection_budget_counts_a_paused_count_above_the_worker_max" {
  command = plan

  variables {
    postgres_connection_budget_check_enabled = true
    k8s_keda_installed                       = true
    n8n_worker_keda_pause                    = true
    n8n_worker_keda_paused_replica_count     = 15
  }

  assert {
    condition     = local.n8n_worker_modeled_max_replicas == 15 && local.n8n_postgres_peak_connections == 240
    error_message = "A paused count of 15 above the worker max of 10 must be modeled (worker 15, peak 240), got worker ${local.n8n_worker_modeled_max_replicas} and peak ${local.n8n_postgres_peak_connections}."
  }

  expect_failures = [check.postgres_pool_size_fits_known_max_connections]
}

run "connection_budget_keeps_the_worker_max_when_the_paused_count_is_below_it" {
  command = plan

  variables {
    postgres_connection_budget_check_enabled = true
    k8s_keda_installed                       = true
    n8n_worker_keda_pause                    = true
    n8n_worker_keda_paused_replica_count     = 0
  }

  assert {
    condition     = local.n8n_worker_modeled_max_replicas == 10 && local.n8n_postgres_peak_connections == 190
    error_message = "A paused count of 0 must keep the worker term at 10 (peak 190), not drop it to 0."
  }
}

run "connection_budget_ignores_a_paused_count_while_pause_is_off" {
  command = plan

  variables {
    postgres_connection_budget_check_enabled = true
    k8s_keda_installed                       = true
    n8n_worker_keda_paused_replica_count     = 15
  }

  assert {
    condition     = local.n8n_worker_modeled_max_replicas == 10 && local.n8n_postgres_peak_connections == 190
    error_message = "A paused count while pause is off is inert and must not be modeled (worker 10, peak 190)."
  }

  expect_failures = [check.worker_keda_paused_replica_count_requires_pause]
}

# n8n_webhook_hpa_enabled exists to let a caller attach their own policy, and
# on the KEDA path it did not: this resource was gated on the KEDA attestation
# alone, so turning the input off removed nothing, and a caller's own VPA or
# custom-metrics HPA ended up fighting this one over the same Deployment. The
# chart's own HPA is off on the KEDA path whatever the input says (see
# the_chart_webhook_hpa_is_off_on_the_keda_path).
run "disabling_the_webhook_hpa_removes_it_on_the_keda_path_too" {
  command = plan

  variables {
    k8s_keda_installed      = true
    n8n_webhook_hpa_enabled = false
  }

  assert {
    condition     = length(kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor) == 0
    error_message = "n8n_webhook_hpa_enabled = false must remove the supplementary HPA on the KEDA path. Leaving it renders a controller the caller asked not to have, competing with whatever they attached instead."
  }

  # The chart must not quietly render one either, or disabling the input just
  # moves which controller owns the Deployment.
  assert {
    condition     = local.k8s_values_final.hpa.webhookProcessor.enabled == false
    error_message = "hpa.webhookProcessor.enabled must follow the same input, so that off means off on both sides."
  }

  # Replica count is a separate concern: the chart renders spec.replicas
  # unconditionally, so the pool holds its floor rather than dropping to zero.
  assert {
    condition     = local.k8s_values_final.webhookProcessor.replicaCount == var.n8n_webhook_hpa_min_replicas
    error_message = "With no autoscaler the webhook pool must still hold n8n_webhook_hpa_min_replicas; disabling autoscaling should remove what changes the count, not the count itself."
  }
}

run "without_keda_the_chart_owns_the_webhook_hpa_alone" {
  command = plan

  variables {
    k8s_keda_installed = false
  }

  # Two controllers on one Deployment fight over the replica count, so off the
  # KEDA path the module must render nothing and leave the chart's HPA to it.
  assert {
    condition     = length(kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor) == 0
    error_message = "Without KEDA the chart renders its own webhook HPA; a second one would fight it for the replica count."
  }

  assert {
    condition     = local.k8s_values_hpa.hpa.webhookProcessor.enabled == true
    error_message = "The chart's webhook HPA must stay enabled on the non-KEDA path."
  }
}

# ── A null boolean input must omit its env var, not render an empty string ────
# tostring(null) is "", and n8n answers an empty boolean with "Invalid boolean
# value for N8N_UNVERIFIED_PACKAGES_ENABLED:" before ignoring it. Caught on a
# live cluster, in the first ten lines of the main pod's very first boot.

run "a_null_boolean_input_renders_no_env_var" {
  command = plan

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_UNVERIFIED_PACKAGES_ENABLED"))
    error_message = "n8n_unverified_packages_enabled defaults to null, and its description promises that omits the variable entirely."
  }

  # Nothing else may render an empty value either: an empty string is a
  # configured-looking non-answer, and n8n treats each one differently.
  assert {
    condition = nonsensitive(length([
      for name, value in local.n8n_env_shared : name if value == ""
    ]) == 0)
    error_message = "An env var rendered with an empty value reached the chart. Gate it on null instead."
  }

  assert {
    condition = length([
      for name, value in local.n8n_env_worker : name if value == ""
    ]) == 0
    error_message = "An env.worker entry rendered with an empty value reached the chart."
  }
}

run "a_set_boolean_input_still_renders_its_env_var" {
  command = plan

  variables {
    n8n_unverified_packages_enabled = true
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_UNVERIFIED_PACKAGES_ENABLED", null) == "true")
    error_message = "Setting n8n_unverified_packages_enabled must still reach the pods."
  }
}

# ── No env name may collide with one the chart computes ───────────────────────
# Chart 2.0 refuses a user env map that names a variable it computes
# (n8n.validateEnv), where chart 1.x applied the duplicate on create and then
# failed the strategic merge patch on every subsequent helm upgrade, rollback
# included. The module's own maps are held to the same rule, and
# local.n8n_managed_env_names is the list that keeps n8n_extra_env from adding one.

run "no_extra_env_name_collides_with_a_chart_rendered_name" {
  command = plan

  variables {
    create_ingress             = true
    k8s_ingress_cluster_issuer = "letsencrypt-prod"
    n8n_metrics_enabled        = true
    n8n_task_runners_enabled   = true
  }

  # Read off chart 2.0.0's templates/_env.tpl (n8n.chartEnv and n8n.secretEnv):
  # every name the chart computes, or reads from a Secret, for some container
  # across the three n8n pod types and the runner sidecar. Anything here has a
  # typed chart value and must be set that way, never put in an env map.
  #
  # Left out on purpose: DB_POSTGRESDB_SSL_ENABLED and
  # DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED, which the chart computes only from
  # database.ssl (the module sets it just to deliver a CA, and drops its own
  # entry for the first on that path, see the_chart_ssl_key_stays_unset_without_a_ca
  # and its siblings), and DB_POSTGRESDB_SSL_CERT / _KEY, which are carved out for
  # a caller's own mutual TLS.
  assert {
    condition = nonsensitive(length(setintersection(
      toset(concat(keys(local.n8n_env_shared), keys(local.n8n_env_task_runner))),
      toset([
        "TZ", "N8N_DEPLOYMENT_ARTIFACT", "N8N_PORT", "N8N_ENCRYPTION_KEY", "N8N_ENCRYPTION_KEY_FILE",
        "DB_TYPE", "DB_POSTGRESDB_DATABASE", "DB_POSTGRESDB_HOST", "DB_POSTGRESDB_PORT",
        "DB_POSTGRESDB_USER", "DB_POSTGRESDB_SCHEMA", "DB_POSTGRESDB_PASSWORD", "DB_POSTGRESDB_SSL_CA",
        "EXECUTIONS_MODE", "N8N_DISABLE_PRODUCTION_MAIN_PROCESS", "N8N_GRACEFUL_SHUTDOWN_TIMEOUT",
        "N8N_WEBHOOK_URL", "N8N_EDITOR_BASE_URL", "N8N_PROXY_HOPS",
        "N8N_RUNNERS_MODE", "N8N_RUNNERS_AUTH_TOKEN", "N8N_RUNNERS_TASK_BROKER_URI",
        "N8N_RUNNERS_AUTO_SHUTDOWN_TIMEOUT", "N8N_RUNNERS_LAUNCHER_LOG_LEVEL",
        "QUEUE_BULL_REDIS_CLUSTER_NODES", "QUEUE_BULL_REDIS_HOST", "QUEUE_BULL_REDIS_PORT",
        "QUEUE_BULL_REDIS_USERNAME", "QUEUE_BULL_REDIS_DB", "QUEUE_BULL_REDIS_PASSWORD",
        "QUEUE_BULL_REDIS_TIMEOUT_THRESHOLD", "QUEUE_BULL_PREFIX", "QUEUE_BULL_REDIS_TLS",
        "QUEUE_BULL_REDIS_DUALSTACK", "QUEUE_HEALTH_CHECK_ACTIVE", "QUEUE_HEALTH_CHECK_PORT",
        "QUEUE_WORKER_LOCK_DURATION", "QUEUE_WORKER_LOCK_RENEW_TIME", "QUEUE_WORKER_STALLED_INTERVAL",
        "EXECUTIONS_TIMEOUT", "EXECUTIONS_TIMEOUT_MAX", "EXECUTIONS_DATA_PRUNE",
        "EXECUTIONS_DATA_MAX_AGE", "EXECUTIONS_DATA_PRUNE_MAX_COUNT",
        "EXECUTIONS_DATA_HARD_DELETE_BUFFER", "EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL",
        "EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL",
        "EXECUTIONS_DATA_SAVE_ON_SUCCESS", "EXECUTIONS_DATA_SAVE_ON_ERROR",
        "EXECUTIONS_DATA_SAVE_ON_PROGRESS", "EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS",
        "N8N_MULTI_MAIN_SETUP_ENABLED", "N8N_MULTI_MAIN_SETUP_KEY_TTL",
        "N8N_MULTI_MAIN_SETUP_CHECK_INTERVAL", "N8N_LICENSE_ACTIVATION_KEY",
      ]),
    )) == 0)
    error_message = "An env var the chart already computes is also in env.shared or env.taskRunner. Chart 2.0 fails the render on it: set the chart's typed value instead."
  }

  # env.worker is held to the same list minus N8N_PROXY_HOPS, which the chart
  # sets on main and the webhook processors only, so a worker needs its own entry.
  assert {
    condition = length(setintersection(
      toset(keys(local.n8n_env_worker)),
      toset([
        "TZ", "N8N_PORT", "DB_TYPE", "EXECUTIONS_MODE", "N8N_GRACEFUL_SHUTDOWN_TIMEOUT",
        "N8N_WEBHOOK_URL", "N8N_EDITOR_BASE_URL", "N8N_RUNNERS_MODE", "N8N_RUNNERS_AUTH_TOKEN",
        "QUEUE_BULL_REDIS_HOST", "QUEUE_HEALTH_CHECK_ACTIVE", "EXECUTIONS_TIMEOUT",
        "EXECUTIONS_DATA_PRUNE", "EXECUTIONS_DATA_SAVE_ON_SUCCESS",
      ]),
    )) == 0
    error_message = "An env var the chart already computes is also in env.worker."
  }

  # env.worker silently wins over a same-named env.shared key, so the module
  # keeps each name in exactly one map.
  assert {
    condition     = nonsensitive(length(setintersection(toset(keys(local.n8n_env_shared)), toset(keys(local.n8n_env_worker)))) == 0)
    error_message = "A name in both env.shared and env.worker would be resolved by chart precedence rather than by the module's intent."
  }
}

# local.n8n_deprecated_env_names: n8n logs a warning on every start while one
# is set. Neither is on n8n_managed_env_names, so only the deprecated-names
# validation can fail these runs.
run "extra_env_rejects_deprecated_binary_data_modes" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "N8N_AVAILABLE_BINARY_DATA_MODES", value = "filesystem" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "extra_env_from_secret_rejects_deprecated_binary_data_modes" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [{ name = "N8N_AVAILABLE_BINARY_DATA_MODES", secret_name = "s", secret_key = "k" }]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

run "extra_env_rejects_deprecated_webhook_url" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "WEBHOOK_URL", value = "https://n8n.example.com" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "extra_env_from_secret_rejects_deprecated_webhook_url" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [{ name = "WEBHOOK_URL", secret_name = "s", secret_key = "k" }]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

# The duplicate check above only sees what the module itself renders, because
# n8n_extra_env is empty in that run. n8n_metrics_enabled sets three names but
# only N8N_METRICS was reserved, so the other two could be appended by a caller
# and the module rendered one of them twice in a single container's env list.
# Kubernetes takes the last, silently, which is the exact failure the reserved
# list exists to prevent.

run "the_metrics_include_toggles_the_module_owns_are_reserved" {
  command = plan

  variables {
    n8n_metrics_enabled = true
    n8n_extra_env = [
      { name = "N8N_METRICS_INCLUDE_QUEUE_METRICS", value = "false" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_metrics_include_toggles_are_reserved_in_the_secret_form_too" {
  command = plan

  variables {
    n8n_metrics_enabled = true
    n8n_extra_env_from_secret = [
      { name = "N8N_METRICS_INCLUDE_CACHE_METRICS", secret_name = "s", secret_key = "k" },
    ]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

# The other side of it: the module still sets all three, exactly once each. A
# reserved name that stops being rendered is just a name the caller can no
# longer set.
run "enabling_metrics_renders_all_three_env_vars_once" {
  command = plan

  variables {
    n8n_metrics_enabled = true
  }

  assert {
    condition = nonsensitive(alltrue([
      for name in [
        "N8N_METRICS",
        "N8N_METRICS_INCLUDE_QUEUE_METRICS",
        "N8N_METRICS_INCLUDE_CACHE_METRICS",
      ] : lookup(local.n8n_env_shared, name, null) == "true"
    ]))
    error_message = "n8n_metrics_enabled must render N8N_METRICS, N8N_METRICS_INCLUDE_QUEUE_METRICS and N8N_METRICS_INCLUDE_CACHE_METRICS, each true."
  }

  # A map has one entry per name, so "once" is structural now; the names must
  # still stay out of the other two maps, where they would repeat.
  assert {
    condition     = !contains(keys(local.n8n_env_worker), "N8N_METRICS") && !contains(keys(local.n8n_env_task_runner), "N8N_METRICS")
    error_message = "The metrics switches belong in env.shared only."
  }
}

# The remaining N8N_METRICS_INCLUDE_* groups are the caller's. Reserving the
# whole N8N_METRICS_ prefix would have been the lazy fix and would have taken
# those away, leaving no way to turn on the webhook, scheduler or DB-pool
# families the module has no opinion about.
run "the_metrics_groups_the_module_does_not_set_stay_callable" {
  command = plan

  variables {
    n8n_metrics_enabled = true
    n8n_extra_env = [
      { name = "N8N_METRICS_INCLUDE_WORKFLOW_ID_LABEL", value = "true" },
    ]
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_METRICS_INCLUDE_WORKFLOW_ID_LABEL", null) == "true")
    error_message = "A N8N_METRICS_INCLUDE_* group the module does not set must remain settable through n8n_extra_env."
  }
}

# ── The external Postgres path honours what the caller configured ─────────────
# The mirror of the external-Redis block above, and added for the same reason:
# port, database and user were hardcoded in the rendered values tree, the last
# two reading from inputs documented "Only used when postgres_backend = cnpg".
# An external Postgres therefore had to be n8n/n8n on 5432 or it was
# unreachable, and nothing failed at plan time to say so.

run "an_external_postgres_uses_the_caller_endpoint" {
  command = plan

  variables {
    postgres_backend = "external"
    db_host          = "postgres.internal.example.com"
    db_port          = 5433
    db_name          = "n8n_prod"
    db_user          = "n8n_app"
    db_password      = "not-a-real-password"
  }

  assert {
    condition     = local.k8s_values_database.database.host == "postgres.internal.example.com"
    error_message = "db_host must reach the chart on the external path."
  }

  assert {
    condition     = local.k8s_values_database.database.port == 5433
    error_message = "db_port must reach the chart on the external path; 5432 is only guaranteed for the CNPG rw Service."
  }

  assert {
    condition     = local.k8s_values_database.database.database == "n8n_prod"
    error_message = "db_name must reach the chart, otherwise an external server whose database is not called \"n8n\" cannot be used."
  }

  assert {
    condition     = local.k8s_values_database.database.user == "n8n_app"
    error_message = "db_user must reach the chart, otherwise an external server whose role is not called \"n8n\" cannot authenticate."
  }
}

run "the_in_cluster_postgres_ignores_external_connection_inputs" {
  command = plan

  variables {
    db_port = 5433
    db_name = "ignored"
    db_user = "ignored"
  }

  assert {
    condition     = local.k8s_values_database.database.port == 5432
    error_message = "The CNPG rw Service listens on 5432; an external port input must not override that."
  }

  assert {
    condition = (
      local.k8s_values_database.database.database == var.cnpg_database_name &&
      local.k8s_values_database.database.user == var.cnpg_database_owner
    )
    error_message = "On the cnpg path the database and owner are what the operator bootstrapped, so the cnpg_* inputs decide them."
  }
}

# F-050: both names are rendered unquoted into the Cluster CR and a connection
# string, so they are validated as unquoted Postgres identifiers.
run "cnpg_database_name_rejects_a_value_that_needs_quoting" {
  command = plan

  variables {
    cnpg_database_name = "n8n-prod"
  }

  expect_failures = [var.cnpg_database_name]
}

run "cnpg_database_owner_rejects_a_leading_digit" {
  command = plan

  variables {
    cnpg_database_owner = "9n8n"
  }

  expect_failures = [var.cnpg_database_owner]
}

# F-050: the two storage-size inputs take the same Kubernetes quantity shape
# every memory input here already enforces.
run "cnpg_storage_size_rejects_a_malformed_quantity" {
  command = plan

  variables {
    cnpg_storage_size = "10 gigs"
  }

  expect_failures = [var.cnpg_storage_size]
}

run "valkey_storage_size_rejects_a_malformed_quantity" {
  command = plan

  variables {
    valkey_storage_size = "8GB"
  }

  expect_failures = [var.valkey_storage_size]
}

run "the_external_postgres_defaults_match_the_cnpg_ones" {
  command = plan

  variables {
    postgres_backend = "external"
    db_host          = "postgres.internal.example.com"
    db_password      = "not-a-real-password"
  }

  # Unset, the two paths must describe the same deployment. Anything else makes
  # "point this at your own Postgres" a silent change of database name.
  assert {
    condition = (
      local.k8s_values_database.database.port == 5432 &&
      local.k8s_values_database.database.database == "n8n" &&
      local.k8s_values_database.database.user == "n8n"
    )
    error_message = "The external path's defaults must match the CNPG path: port 5432, database n8n, user n8n."
  }
}

run "no_cnpg_cluster_is_planned_on_the_external_path" {
  command = plan

  variables {
    postgres_backend = "external"
    db_host          = "postgres.internal.example.com"
    db_password      = "not-a-real-password"
  }

  assert {
    condition     = length(kubectl_manifest.cnpg_cluster) == 0
    error_message = "postgres_backend = \"external\" must plan no CNPG Cluster; the caller's server is the database."
  }
}

run "an_external_postgres_without_a_host_is_rejected" {
  command = plan

  variables {
    postgres_backend = "external"
    db_password      = "not-a-real-password"
  }

  expect_failures = [var.db_host]
}

run "a_database_port_outside_the_tcp_range_is_rejected" {
  command = plan

  variables {
    db_port = 70000
  }

  expect_failures = [var.db_port]
}

# ── Postgres TLS has exactly one source per name ──────────────────────────────
# DB_POSTGRESDB_SSL_ENABLED and DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED are
# expressed through env.shared (db_postgresdb_ssl_enabled and
# db_postgresdb_ssl_reject_unauthorized), not through the chart's
# database.ssl.enabled/.rejectUnauthorized, which compute the same two names:
# chart 2.0 fails the render when an env map repeats a name it computes
# (n8n.validateEnv), where chart 1.x rendered both entries and wedged every later
# helm upgrade on the duplicate. The one exception is database.ssl.ca, the only
# way to deliver a CA bundle to the chart: see
# "a_ca_bundle_reaches_the_chart_without_duplicating_ssl_enabled" below for how
# that case avoids the same collision.

run "the_chart_ssl_key_stays_unset_without_a_ca" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled = true
  }

  assert {
    condition     = !contains(keys(local.k8s_values_database.database), "ssl")
    error_message = "database.ssl must stay unset with no CA configured: the chart computes DB_POSTGRESDB_SSL_ENABLED from its enable flag, and DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED from rejectUnauthorized, both names this module already emits."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "DB_POSTGRESDB_SSL_ENABLED", null) == "true")
    error_message = "DB_POSTGRESDB_SSL_ENABLED must be rendered through env.shared when no CA is being delivered."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED", null) == "false")
    error_message = "db_postgresdb_ssl_reject_unauthorized must default to false, preserving this module's original behavior."
  }
}

run "disabling_tls_still_leaves_the_chart_key_unset" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled = false
  }

  assert {
    condition     = !contains(keys(local.k8s_values_database.database), "ssl")
    error_message = "database.ssl must stay unset on both sides of db_postgresdb_ssl_enabled."
  }
}

# A fixed, framing-valid test CA. Not a real issuing authority; only the PEM
# delimiters are exercised by the variable's own validation and by these
# plan-time assertions.
run "a_ca_bundle_reaches_the_chart_without_duplicating_ssl_enabled" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled             = true
    db_postgresdb_ssl_reject_unauthorized = true
    db_postgresdb_ssl_ca_pem              = "  -----BEGIN CERTIFICATE-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END CERTIFICATE-----  \n"
  }

  # The chart renders DB_POSTGRESDB_SSL_ENABLED from database.ssl.enabled on its
  # own, so the module must not also carry it in env.shared: chart 2.0 fails the
  # render on the duplicate.
  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "DB_POSTGRESDB_SSL_ENABLED"))
    error_message = "DB_POSTGRESDB_SSL_ENABLED must not be rendered through env.shared once the chart already carries it through database.ssl.enabled."
  }

  # env.shared stays the one source of DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED
  # regardless: the chart's own database.ssl.rejectUnauthorized is pinned true
  # by local.postgres_ssl_ca_values, which suppresses its conditional render of
  # that same name.
  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED", null) == "true")
    error_message = "DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED must still be rendered through env.shared even while a CA is active."
  }

  assert {
    condition = local.k8s_values_database.database.ssl == {
      enabled            = true
      rejectUnauthorized = true
      ca                 = "-----BEGIN CERTIFICATE-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END CERTIFICATE-----"
    }
    error_message = "database.ssl must carry the trimmed CA with enabled and rejectUnauthorized both pinned true."
  }
}

# A chart repository mirror must serve the pinned version verbatim (see
# n8n_chart_repository), and every chart 2.x renders DB_POSTGRESDB_SSL_ENABLED
# from database.ssl.enabled, so the module drops its own entry whatever the
# repository: env.shared must not carry a second one, or chart 2.0 fails the
# render on the duplicate. Chart 1.x needed a per-version gate for this
# (n8n_chart_renders_postgres_ssl_enabled), which went with chart 1.x support.
run "a_mirrored_chart_leaves_ssl_enabled_to_the_chart_too" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled             = true
    db_postgresdb_ssl_reject_unauthorized = true
    db_postgresdb_ssl_ca_pem              = "-----BEGIN CERTIFICATE-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END CERTIFICATE-----"
    n8n_chart_repository                  = "oci://registry.example.com/mirror/n8n-helm-chart"
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "DB_POSTGRESDB_SSL_ENABLED"))
    error_message = "A mirrored chart renders DB_POSTGRESDB_SSL_ENABLED from database.ssl.enabled like the upstream one, so env.shared must not carry a duplicate."
  }
}

# A chart 2.x prerelease is no different: every chart 2.x computes the name from
# database.ssl.enabled, so the module has no unverifiable case to fall back on
# (chart 1.x prereleases, which might predate the 1.15 fix, were the reason the
# gate once failed open).
run "a_chart_2_x_prerelease_leaves_ssl_enabled_to_the_chart_too" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled             = true
    db_postgresdb_ssl_reject_unauthorized = true
    db_postgresdb_ssl_ca_pem              = "-----BEGIN CERTIFICATE-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END CERTIFICATE-----"
    n8n_chart_version                     = "2.1.0-rc.1"
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "DB_POSTGRESDB_SSL_ENABLED"))
    error_message = "A chart 2.x prerelease renders DB_POSTGRESDB_SSL_ENABLED from database.ssl.enabled too, so env.shared must not carry a duplicate."
  }
}

# ── Postgres TLS plan-time warnings ────────────────────────────────────────────

run "a_ca_with_verification_off_is_warned_about" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled             = true
    db_postgresdb_ssl_reject_unauthorized = false
    db_postgresdb_ssl_ca_pem              = "-----BEGIN CERTIFICATE-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END CERTIFICATE-----"
  }

  expect_failures = [check.db_postgresdb_ssl_ca_pem_requires_verification]
}

run "a_ca_with_tls_off_entirely_is_warned_about_too" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled = false
    db_postgresdb_ssl_ca_pem  = "-----BEGIN CERTIFICATE-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END CERTIFICATE-----"
  }

  expect_failures = [check.db_postgresdb_ssl_ca_pem_requires_verification]
}

run "verification_on_with_a_ca_draws_no_warning" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled             = true
    db_postgresdb_ssl_reject_unauthorized = true
    db_postgresdb_ssl_ca_pem              = "-----BEGIN CERTIFICATE-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END CERTIFICATE-----"
  }
}

# NODE_TLS_REJECT_UNAUTHORIZED=0 only matters on the no-CA verifying path: see
# the comment on check.postgres_ssl_verification_disabled_by_node_tls_env
# (n8n.tf) for why a CA makes the variable irrelevant.
run "node_tls_reject_unauthorized_env_defeats_verification_with_no_ca" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled             = true
    db_postgresdb_ssl_reject_unauthorized = true
    n8n_extra_env = [
      { name = "NODE_TLS_REJECT_UNAUTHORIZED", value = "0" },
    ]
  }

  expect_failures = [check.postgres_ssl_verification_disabled_by_node_tls_env]
}

run "node_tls_reject_unauthorized_env_is_moot_once_a_ca_is_set" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled             = true
    db_postgresdb_ssl_reject_unauthorized = true
    db_postgresdb_ssl_ca_pem              = "-----BEGIN CERTIFICATE-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END CERTIFICATE-----"
    n8n_extra_env = [
      { name = "NODE_TLS_REJECT_UNAUTHORIZED", value = "0" },
    ]
  }
}

run "node_tls_reject_unauthorized_env_is_fine_with_verification_off" {
  command = plan

  variables {
    db_postgresdb_ssl_enabled             = true
    db_postgresdb_ssl_reject_unauthorized = false
    n8n_extra_env = [
      { name = "NODE_TLS_REJECT_UNAUTHORIZED", value = "0" },
    ]
  }
}

# ── db_postgresdb_ssl_ca_pem's own validation ──────────────────────────────────

run "ca_pem_rejects_text_without_pem_framing" {
  command = plan

  variables {
    db_postgresdb_ssl_ca_pem = "not a certificate"
  }

  expect_failures = [var.db_postgresdb_ssl_ca_pem]
}

# 128 * 1024 "A"s, well past what either bundle below needs; substr trims to
# the exact body length each test wants. Built from two nested range() calls,
# each under range()'s own 1024-value cap, rather than one call for the whole
# ~131 KB body.
run "ca_pem_rejects_a_bundle_over_the_env_var_size_limit" {
  command = plan

  variables {
    # One character of body past the 131050 trimmed-length limit.
    db_postgresdb_ssl_ca_pem = "-----BEGIN CERTIFICATE-----\n${substr(join("", [for i in range(128) : join("", [for j in range(1024) : "A"])]), 0, 131050 - length("-----BEGIN CERTIFICATE-----\n\n-----END CERTIFICATE-----") + 1)}\n-----END CERTIFICATE-----"
  }

  expect_failures = [var.db_postgresdb_ssl_ca_pem]
}

run "ca_pem_accepts_a_bundle_at_exactly_the_size_limit" {
  command = plan

  variables {
    db_postgresdb_ssl_reject_unauthorized = true
    db_postgresdb_ssl_ca_pem              = "-----BEGIN CERTIFICATE-----\n${substr(join("", [for i in range(128) : join("", [for j in range(1024) : "A"])]), 0, 131050 - length("-----BEGIN CERTIFICATE-----\n\n-----END CERTIFICATE-----"))}\n-----END CERTIFICATE-----"
  }

  assert {
    condition = (
      length(base64encode(trimspace(var.db_postgresdb_ssl_ca_pem))) / 4 * 3 -
      length(regex("=*$", base64encode(trimspace(var.db_postgresdb_ssl_ca_pem)))) == 131050
    )
    error_message = "Test setup error: the generated bundle must be exactly 131050 bytes to exercise the boundary."
  }
}

# length() counts grapheme clusters, so a CRLF pair counts once: a bundle
# saved with Windows line endings can be exactly 131050 characters (the old
# character-based limit) while actually 131051 UTF-8 bytes. The byte-based
# rule must reject it (mirrors n8n-io/terraform-aws-n8n#215).
run "ca_pem_rejects_a_windows_line_ending_bundle_over_the_byte_limit" {
  command = plan

  # Framing "-----BEGIN CERTIFICATE-----\r\n" + "\n-----END CERTIFICATE-----"
  # is 55 UTF-8 bytes (length() reports 54: it counts the CRLF pair as one
  # grapheme cluster). 131051 - 55 = 130996 bytes of body makes the whole
  # value 131051 bytes but only 131050 characters, the same value the old
  # character-based rule would have accepted.
  variables {
    db_postgresdb_ssl_reject_unauthorized = true
    db_postgresdb_ssl_ca_pem              = "-----BEGIN CERTIFICATE-----\r\n${substr(join("", [for i in range(128) : join("", [for j in range(1024) : "A"])]), 0, 130996)}\n-----END CERTIFICATE-----"
  }

  expect_failures = [var.db_postgresdb_ssl_ca_pem]
}

# One byte under the limit above: the same CRLF framing, trimmed to exactly
# 131050 UTF-8 bytes, must still be accepted.
run "ca_pem_accepts_a_windows_line_ending_bundle_at_the_byte_limit" {
  command = plan

  variables {
    db_postgresdb_ssl_reject_unauthorized = true
    db_postgresdb_ssl_ca_pem              = "-----BEGIN CERTIFICATE-----\r\n${substr(join("", [for i in range(128) : join("", [for j in range(1024) : "A"])]), 0, 130995)}\n-----END CERTIFICATE-----"
  }

  assert {
    condition = (
      length(base64encode(trimspace(var.db_postgresdb_ssl_ca_pem))) / 4 * 3 -
      length(regex("=*$", base64encode(trimspace(var.db_postgresdb_ssl_ca_pem)))) == 131050
    )
    error_message = "Test setup error: the generated bundle must be exactly 131050 bytes to exercise the byte boundary with CRLF framing."
  }
}

run "ca_pem_null_is_the_default" {
  command = plan

  assert {
    condition     = var.db_postgresdb_ssl_ca_pem == null
    error_message = "db_postgresdb_ssl_ca_pem must default to null."
  }
}

# ── Binary-data mode is the caller's to set, through the input ────────────────
# These two names went reserved, then unreserved, then reserved again, and the
# round trip is the point. The chart never renders them: 1.10.0 emits them only
# from the n8n.s3Env helper, gated on s3.enabled, which this module pins false.
# So the original guard blocked a name nothing set, and unreserving them was the
# right call at the time, because n8n defaults binary data to "database" in the
# scaling mode this module always runs and a caller needed some way to say
# otherwise. n8n_binary_data_mode is that way now, and it comes with the
# shared-mount check the raw env var could never have.

run "a_caller_can_choose_filesystem_binary_data" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_binary_data_path = "/opt/n8n-shared"

    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]

    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
  }

  assert {
    condition = nonsensitive(length(setintersection(
      toset(keys(local.n8n_env_shared)),
      toset(["N8N_DEFAULT_BINARY_DATA_MODE", "N8N_STORAGE_PATH"]),
    )) == 2)
    error_message = "A caller must be able to put binary data on a shared volume; both names have to reach env.shared."
  }

  # One map owns each name: env.worker would silently win over env.shared, so
  # the pair must not be split across them.
  assert {
    condition     = !contains(keys(local.n8n_env_worker), "N8N_DEFAULT_BINARY_DATA_MODE") && !contains(keys(local.n8n_env_worker), "N8N_STORAGE_PATH")
    error_message = "The binary data names live in env.shared only."
  }
}

# F-047/F-048: a trailing slash passed the old alltrue() list, because
# strcontains("//") cannot see the empty segment a trailing slash creates on
# its own, and handed n8n a double-slash storage path.
run "binary_data_path_rejects_a_trailing_slash" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_binary_data_path = "/opt/x/"
  }

  expect_failures = [var.n8n_binary_data_path]
}

# The module provisions no object storage, and chart 2.0 removed s3.storage.mode,
# so there is no s3 block in the values tree at all. s3.enabled defaults to false
# in the chart, which is what keeps its s3 env helpers from rendering
# N8N_DEFAULT_BINARY_DATA_MODE = s3, a name a caller may now set through the
# typed input.
run "no_s3_block_reaches_the_chart_so_it_never_renders_those_names" {
  command = plan

  assert {
    condition     = !contains(keys(local.k8s_values_final), "s3")
    error_message = "The values tree must carry no s3 block: s3.enabled defaults to false in chart 2.0, and sending the removed s3.storage.mode fails its render."
  }
}

# ── Twelve inputs that reached nothing ────────────────────────────────────────
# Every input below was declared, documented, validated by a check block, and
# then never rendered into the chart values, so setting it passed validation and
# changed nothing in the cluster. tflint's terraform_unused_declarations cannot
# see this class of defect: a check-block reference counts as a use, so an input
# consulted only by an assertion looks used while doing nothing.
#
# These runs are the guard. They assert the wiring, not the validation, because
# the validation was already correct while the wiring was absent.

run "a_custom_image_repository_reaches_the_chart" {
  command = plan

  variables {
    n8n_image_repository      = "ghcr.io/example/n8n-with-nodes"
    n8n_image_tag             = "3.4.1-custom"
    n8n_task_runners_enabled  = true
    n8n_task_runner_image_tag = "3.4.1"
  }

  assert {
    condition     = local.k8s_values_image.image.repository == "ghcr.io/example/n8n-with-nodes"
    error_message = "n8n_image_repository must render image.repository, or a caller's custom image is accepted and then ignored while the pods run the chart default."
  }

  assert {
    condition     = local.k8s_values_image.image.tag == "3.4.1-custom"
    error_message = "n8n_image_tag must render image.tag."
  }

  assert {
    condition     = local.k8s_values_task_runners.taskRunners.image.tag == "3.4.1"
    error_message = "n8n_task_runner_image_tag must render taskRunners.image.tag: on a custom application image the chart's fallback resolves a runner tag that n8nio/runners never published."
  }
}

run "image_keys_stay_unset_when_the_caller_names_nothing" {
  command = plan

  assert {
    condition     = !contains(keys(local.k8s_values_image.image), "repository")
    error_message = "image.repository must be omitted when n8n_image_repository is null, so the chart's own repository applies."
  }

  assert {
    condition     = !contains(keys(local.k8s_values_task_runners.taskRunners), "image")
    error_message = "taskRunners.image must be omitted when n8n_task_runner_image_tag is null, so the chart falls back to the application image tag."
  }
}

run "a_task_runner_image_repository_reaches_the_chart" {
  command = plan

  variables {
    n8n_task_runner_image_repository = "registry.example.com/n8nio/runners"
  }

  assert {
    condition     = local.k8s_values_task_runners.taskRunners.image.repository == "registry.example.com/n8nio/runners"
    error_message = "n8n_task_runner_image_repository must render taskRunners.image.repository."
  }

  assert {
    condition     = !contains(keys(local.k8s_values_task_runners.taskRunners.image), "tag")
    error_message = "taskRunners.image.tag must stay omitted when only the repository is set."
  }
}

run "task_runner_image_repository_and_tag_share_one_image_object" {
  command = plan

  variables {
    n8n_task_runner_image_repository = "registry.example.com/n8nio/runners"
    n8n_task_runner_image_tag        = "3.4.1"
  }

  assert {
    condition     = local.k8s_values_task_runners.taskRunners.image.repository == "registry.example.com/n8nio/runners" && local.k8s_values_task_runners.taskRunners.image.tag == "3.4.1"
    error_message = "taskRunners.image must carry both repository and tag, not one overwriting the other."
  }
}

run "task_runner_image_repository_is_ignored_when_runners_are_disabled" {
  command = plan

  variables {
    n8n_task_runners_enabled         = false
    n8n_task_runner_image_repository = "registry.example.com/n8nio/runners"
  }

  assert {
    condition     = !contains(keys(local.k8s_values_task_runners.taskRunners), "image")
    error_message = "taskRunners.image must be omitted when task runners are disabled."
  }

  # The warning is the plan-time counterpart of this omission.
  expect_failures = [check.task_runner_image_repository_requires_task_runners]
}

run "task_runner_image_repository_rejects_scheme_prefix" {
  command = plan

  variables {
    n8n_task_runner_image_repository = "https://registry.example.com/n8nio/runners"
  }

  expect_failures = [var.n8n_task_runner_image_repository]
}

run "task_runner_image_repository_rejects_inline_tag" {
  command = plan

  variables {
    n8n_task_runner_image_repository = "registry.example.com/n8nio/runners:3.4.1"
  }

  expect_failures = [var.n8n_task_runner_image_repository]
}

run "task_runner_image_repository_rejects_empty_string" {
  command = plan

  variables {
    n8n_task_runner_image_repository = ""
  }

  expect_failures = [var.n8n_task_runner_image_repository]
}

# Docker's 255-character limit applies to the repository path after it
# normalizes the reference (distribution/reference v0.6.0), not to the whole
# string. The registry host does not count, and a single-component Docker Hub
# name counts an implicit "library/" prefix. Each pair below is the last
# accepted and first rejected length for one side of that rule, on both
# repository inputs. An accepting run carries no assert: a rejected value
# fails the plan, so a run that plans cleanly is the whole check.
run "image_repositories_accept_255_character_path_behind_a_registry" {
  command = plan

  variables {
    n8n_image_repository             = "registry.example.com/${join("", [for _ in range(255) : "a"])}"
    n8n_image_tag                    = "3.4.1"
    n8n_task_runner_image_repository = "registry.example.com/${join("", [for _ in range(255) : "a"])}"
    n8n_task_runner_image_tag        = "3.4.1"
  }
}

run "image_repository_rejects_256_character_path_behind_a_registry" {
  command = plan

  variables {
    n8n_image_repository = "registry.example.com/${join("", [for _ in range(256) : "a"])}"
  }

  expect_failures = [var.n8n_image_repository]
}

run "task_runner_image_repository_rejects_256_character_path_behind_a_registry" {
  command = plan

  variables {
    n8n_task_runner_image_repository = "registry.example.com/${join("", [for _ in range(256) : "a"])}"
  }

  expect_failures = [var.n8n_task_runner_image_repository]
}

run "image_repositories_accept_247_character_bare_name" {
  command = plan

  variables {
    n8n_image_repository             = join("", [for _ in range(247) : "a"])
    n8n_image_tag                    = "3.4.1"
    n8n_task_runner_image_repository = join("", [for _ in range(247) : "a"])
    n8n_task_runner_image_tag        = "3.4.1"
  }
}

run "image_repository_rejects_248_character_bare_name" {
  command = plan

  variables {
    n8n_image_repository = join("", [for _ in range(248) : "a"])
  }

  expect_failures = [var.n8n_image_repository]
}

run "task_runner_image_repository_rejects_248_character_bare_name" {
  command = plan

  variables {
    n8n_task_runner_image_repository = join("", [for _ in range(248) : "a"])
  }

  expect_failures = [var.n8n_task_runner_image_repository]
}

# "a_b.c" contains a dot, so Docker first takes it for a registry host, but a
# host label cannot contain "_", so Parse counts it as part of the path: the
# whole 255- or 256-character string is the path here.
run "image_repositories_accept_255_character_path_with_underscore_first_component" {
  command = plan

  variables {
    n8n_image_repository             = "a_b.c/${join("", [for _ in range(249) : "a"])}"
    n8n_image_tag                    = "3.4.1"
    n8n_task_runner_image_repository = "a_b.c/${join("", [for _ in range(249) : "a"])}"
    n8n_task_runner_image_tag        = "3.4.1"
  }
}

run "image_repository_rejects_256_character_path_with_underscore_first_component" {
  command = plan

  variables {
    n8n_image_repository = "a_b.c/${join("", [for _ in range(250) : "a"])}"
  }

  expect_failures = [var.n8n_image_repository]
}

run "task_runner_image_repository_rejects_256_character_path_with_underscore_first_component" {
  command = plan

  variables {
    n8n_task_runner_image_repository = "a_b.c/${join("", [for _ in range(250) : "a"])}"
  }

  expect_failures = [var.n8n_task_runner_image_repository]
}

# ── Runner repository plan-time warnings ──────────────────────────────────────

run "task_runner_image_repository_without_task_runners_warns" {
  command = plan

  variables {
    n8n_task_runners_enabled         = false
    n8n_task_runner_image_repository = "myregistry.example.com/runners"
  }

  expect_failures = [check.task_runner_image_repository_requires_task_runners]
}

run "task_runner_image_repository_with_task_runners_draws_no_warning" {
  command = plan

  variables {
    n8n_task_runner_image_repository = "myregistry.example.com/runners"
  }
}

# A runner repository with no tag falls back to n8n_image_tag. A non-version
# one is a tag the runner repository is unlikely to publish.
run "custom_task_runner_repository_with_a_custom_app_tag_warns" {
  command = plan

  variables {
    n8n_image_tag                    = "3.4.1-mypackages"
    n8n_task_runner_image_repository = "myregistry.example.com/runners"
  }

  expect_failures = [check.custom_task_runner_repository_needs_an_explicit_tag]
}

# The module's own default tag is a bare version, so a mirror of the stock
# runners image resolves correctly with no tag set: the warning stays quiet.
run "custom_task_runner_repository_on_the_default_tag_draws_no_warning" {
  command = plan

  variables {
    n8n_task_runner_image_repository = "myregistry.example.com/runners"
  }
}

run "custom_task_runner_repository_with_a_runner_tag_draws_no_warning" {
  command = plan

  variables {
    n8n_image_tag                    = "3.4.1-mypackages"
    n8n_task_runner_image_repository = "myregistry.example.com/runners"
    n8n_task_runner_image_tag        = "3.4.1"
  }
}

# Both repositories custom, a non-version app tag, and no runner tag. The
# sidecar pulls from the custom runner repository, not n8nio/runners, so only
# the repository-aware check may fire; the run fails if the older
# public-repository check fires too.
run "custom_image_and_runner_repository_without_runner_tag_warns_once" {
  command = plan

  variables {
    n8n_image_repository             = "myregistry.example.com/n8n"
    n8n_image_tag                    = "3.4.1-mypackages"
    n8n_task_runner_image_repository = "myregistry.example.com/runners"
  }

  expect_failures = [check.custom_task_runner_repository_needs_an_explicit_tag]
}

# The rescoped check still fires for the default runner repository.
run "custom_image_with_the_default_runner_repository_still_warns" {
  command = plan

  variables {
    n8n_image_repository = "myregistry.example.com/n8n"
    n8n_image_tag        = "3.4.1-mypackages"
  }

  expect_failures = [check.custom_image_tag_needs_a_task_runner_tag]
}

# Only the runner repository is set, so the ServiceAccount's pull secrets still
# have an image to authenticate: the check stays silent.
run "image_pull_secrets_with_only_a_runner_mirror_do_not_warn" {
  command = plan

  variables {
    n8n_image_pull_secrets           = ["registry-creds"]
    n8n_task_runner_image_repository = "myregistry.example.com/runners"
  }
}

# Disabling task runners removes the justification a lone runner mirror gave:
# the sidecar never deploys, so the secrets go unused.
run "image_pull_secrets_with_a_disabled_runner_mirror_warns" {
  command = plan

  variables {
    n8n_image_pull_secrets           = ["registry-creds"]
    n8n_task_runner_image_repository = "myregistry.example.com/runners"
    n8n_task_runners_enabled         = false
  }

  expect_failures = [check.task_runner_image_repository_requires_task_runners, check.image_pull_secrets_need_a_custom_image]
}

# ── Pod shutdown budget ───────────────────────────────────────────────────────
# n8n_termination_grace_period reached N8N_GRACEFUL_SHUTDOWN_TIMEOUT (through
# the chart's redis.worker.timeout) and nothing else. The pod's own
# terminationGracePeriodSeconds stayed on the chart's 60, so n8n was killed
# before the budget it had been handed ran out, and raising the input widened
# the gap instead of closing it.
run "the_pod_outlives_the_shutdown_budget_it_was_given" {
  command = plan

  # Kubernetes starts the grace period at deletion, runs preStop, and sends
  # SIGTERM only once preStop returns. The pod therefore needs the drain sleep
  # plus n8n's budget, not the budget alone.
  assert {
    condition = local.k8s_values_final.lifecycle.main.terminationGracePeriodSeconds == (
      var.n8n_termination_grace_period + var.n8n_prestop_sleep
    )
    error_message = "The main pod's terminationGracePeriodSeconds must cover the preStop sleep plus n8n's shutdown budget, or the kubelet sends SIGKILL while n8n still believes it has time to finish."
  }

  assert {
    condition = local.k8s_values_final.lifecycle.worker.terminationGracePeriodSeconds == (
      var.n8n_termination_grace_period + var.n8n_prestop_sleep
    )
    error_message = "Workers are the family this matters most for: a SIGKILL here kills an execution mid-run."
  }

  # N8N_GRACEFUL_SHUTDOWN_TIMEOUT comes from the chart's shared ConfigMap, so
  # it reaches webhook processors too despite living under a redis.worker key.
  # The grace period has to follow it there.
  assert {
    condition = local.k8s_values_final.lifecycle.webhookProcessor.terminationGracePeriodSeconds == (
      var.n8n_termination_grace_period + var.n8n_prestop_sleep
    )
    error_message = "Webhook processors read the same N8N_GRACEFUL_SHUTDOWN_TIMEOUT, so they need the same pod grace period."
  }

  # The other half of the pair, which was already correct and must stay so:
  # the value n8n itself is told.
  assert {
    condition     = local.k8s_values_final.redis.worker.timeout == var.n8n_termination_grace_period
    error_message = "redis.worker.timeout must keep carrying n8n_termination_grace_period into N8N_GRACEFUL_SHUTDOWN_TIMEOUT; setting it a second way in an env map would fail the chart's render, because the chart computes that name itself (n8n.validateEnv)."
  }
}

# The drain delay is a pod lifecycle hook, not application configuration. It
# was rendered as an N8N_PRESTOP_SLEEP environment variable that no chart
# template references and n8n does not declare, so raising the input changed
# nothing and the real window stayed on the chart's hardcoded `sleep 10`.
run "the_prestop_sleep_reaches_the_lifecycle_hook" {
  command = plan

  variables {
    n8n_prestop_sleep = 25
  }

  assert {
    condition     = local.k8s_values_final.lifecycle.main.preStop.command == ["/bin/sh", "-c", "sleep 25"]
    error_message = "n8n_prestop_sleep must render the preStop command, or the drain window stays on the chart's hardcoded sleep 10 whatever the caller sets."
  }

  assert {
    condition     = local.k8s_values_final.lifecycle.worker.preStop.command == ["/bin/sh", "-c", "sleep 25"]
    error_message = "Workers need the same drain delay: they hold the queue connection the main hands work to."
  }

  assert {
    condition     = local.k8s_values_final.lifecycle.webhookProcessor.preStop.command == ["/bin/sh", "-c", "sleep 25"]
    error_message = "Webhook processors take inbound production traffic, so they are the family where a missed endpoint removal is most visible."
  }

  assert {
    condition     = local.k8s_values_final.lifecycle.main.preStop.enabled == true
    error_message = "The preStop hook must stay enabled; the command is ignored when the chart's enabled flag is false."
  }
}

# The name is gone, not merely unused. An env var nobody reads is worse than
# absent: it reads as configuration, and the next person to debug a drain
# problem finds it set to the value they asked for and looks elsewhere.
run "the_dead_prestop_env_var_is_not_rendered" {
  command = plan

  assert {
    condition = nonsensitive(!anytrue([
      for m in [local.n8n_env_shared, local.n8n_env_worker, local.n8n_env_task_runner] :
      contains(keys(m), "N8N_PRESTOP_SLEEP")
    ]))
    error_message = "N8N_PRESTOP_SLEEP must not be rendered: no chart template references it and n8n declares no such variable, so it is configuration-shaped noise in every container's environment."
  }
}

# Raising the input has to move the pod's period with it. This is the case that
# failed before: asking for a long drain bought a longer n8n budget inside an
# unchanged 60 second pod lifetime.
run "a_longer_drain_moves_the_pod_grace_period_too" {
  command = plan

  variables {
    n8n_termination_grace_period = 300
    n8n_prestop_sleep            = 15
  }

  assert {
    condition     = local.k8s_values_final.lifecycle.worker.terminationGracePeriodSeconds == 315
    error_message = "A 300 second shutdown budget behind a 15 second drain needs a 315 second pod grace period; anything less kills executions the operator explicitly budgeted for."
  }

  assert {
    condition     = local.k8s_values_final.redis.worker.timeout == 300
    error_message = "n8n's own budget must still be the raw input, not the sum: it starts counting after preStop, not before."
  }
}

# Both inputs are added together to size an integer PodSpec field, so a
# fraction in either one renders a grace period Kubernetes will not take. The
# plan is the only place that can say so: `sleep 10.5` is a perfectly good
# hook, the helm release renders without complaint, and it is the API server
# that rejects the Deployment on apply.
run "a_fractional_drain_is_rejected_before_the_api_server_sees_it" {
  command = plan

  variables {
    n8n_prestop_sleep = 10.5
  }

  expect_failures = [var.n8n_prestop_sleep]
}

run "a_fractional_shutdown_budget_is_rejected_too" {
  command = plan

  variables {
    n8n_termination_grace_period = 90.5
  }

  expect_failures = [var.n8n_termination_grace_period]
}


# ── ServiceAccount ownership ──────────────────────────────────────────────────
# The chart renders imagePullSecrets nowhere, on the pod spec or on the
# ServiceAccount, so attaching them to the account the pods already run as is
# the only lever a private registry has. That means the module takes the
# account over, but only when there is something to attach.
#
# Both keys below were hardcoded (create = true, name = "n8n") while the locals
# and the ServiceAccount resource decided otherwise, so the whole input was a
# no-op: an account was created that no pod ever ran as. No assertion covered
# the serviceAccount values, which is exactly how it survived.
run "the_chart_keeps_its_service_account_by_default" {
  command = plan

  assert {
    condition     = local.k8s_values_final.serviceAccount.create == true
    error_message = "With no image pull secrets the chart must go on creating its own ServiceAccount, or an existing deployment's account changes owner for no reason."
  }

  assert {
    condition     = local.k8s_values_final.serviceAccount.name == "n8n"
    error_message = "The default account name must stay \"n8n\", the name the chart has always used, so nothing moves for a deployment that does not use image pull secrets."
  }
}

run "image_pull_secrets_hand_the_service_account_to_the_module" {
  command = plan

  variables {
    n8n_image_pull_secrets = ["registry-creds"]
    n8n_image_repository   = "registry.internal.example.com/n8n"
  }

  assert {
    condition     = local.k8s_values_final.serviceAccount.create == false
    error_message = "With image pull secrets set the chart must stop creating the account, or Helm and Terraform both own one and the apply fails on a name that already exists."
  }

  # The two owners use different names on purpose: the module's account is
  # created alongside the chart's on the apply that first enables this, rather
  # than colliding with it.
  assert {
    condition     = local.k8s_values_final.serviceAccount.name == "n8n-pull"
    error_message = "The chart must be pointed at the module's own account name. Pointing it at the chart's name collides with the account Helm still owns on the enabling apply."
  }

  assert {
    condition     = local.k8s_values_final.serviceAccount.name == local.n8n_service_account_name
    error_message = "The chart's serviceAccount.name and the ServiceAccount resource in n8n.tf must read the same local, or the pods run as an account that carries no pull secrets."
  }

  assert {
    condition     = one(kubernetes_service_account_v1.n8n[*].metadata[0].name) == "n8n-pull"
    error_message = "The module must create the account it points the chart at."
  }

  assert {
    condition = toset([
      for secret in one(kubernetes_service_account_v1.n8n[*].image_pull_secret) : secret.name
    ]) == toset(["registry-creds"])
    error_message = "The module-managed ServiceAccount must attach every configured image pull secret."
  }
}

run "n8n_image_pull_secrets_rejects_an_overlong_label" {
  command = plan

  variables {
    # 64 characters: one past the per-label limit, far under the 253 total.
    n8n_image_pull_secrets = [join("", [for i in range(64) : "a"])]
  }

  expect_failures = [var.n8n_image_pull_secrets]
}

run "n8n_image_pull_secrets_accepts_a_63_character_label" {
  command = plan

  variables {
    n8n_image_pull_secrets = [join("", [for i in range(63) : "a"])]
    n8n_image_repository   = "registry.internal.example.com/n8n"
  }

  assert {
    condition     = local.k8s_values_final.serviceAccount.create == false
    error_message = "A 63-character label is valid and must hand the service account to the module."
  }
}

# ── The single main pod's rollout strategy ────────────────────────────────────
# The chart ships `strategy: {}` behind a `with`, so it renders nothing and the
# Deployment takes Kubernetes' default: RollingUpdate at maxSurge 25%, which
# rounds up to one on a one-replica Deployment. That runs two n8n mains for the
# length of every rollout, and Community edition has no leader election to
# arbitrate them.
run "the_main_rolls_without_overlap_by_default" {
  command = plan

  assert {
    condition     = local.k8s_values_final.strategy.type == "Recreate"
    error_message = "The main Deployment must default to Recreate. Left unset, the chart renders no strategy and Kubernetes surges a second main on every rollout, which duplicates schedule triggers with nothing logging that it happened."
  }

  assert {
    condition     = !contains(keys(local.k8s_values_final.strategy), "rollingUpdate")
    error_message = "Recreate must not carry a rollingUpdate block; the API server rejects the combination."
  }
}

# The alternative has to be zero-overlap too. RollingUpdate without an explicit
# maxSurge = 0 is the surging default under another name, so rendering the type
# alone would reintroduce exactly the bug this input exists to remove.
run "rolling_update_is_rendered_with_no_surge" {
  command = plan

  variables {
    n8n_main_strategy = "RollingUpdate"
  }

  assert {
    condition     = local.k8s_values_final.strategy.type == "RollingUpdate"
    error_message = "n8n_main_strategy = RollingUpdate must reach the chart."
  }

  assert {
    condition     = local.k8s_values_final.strategy.rollingUpdate.maxSurge == 0
    error_message = "RollingUpdate must render maxSurge = 0. Without it Kubernetes defaults to 25%, which is one extra pod on a one-replica Deployment, which is two mains."
  }

  assert {
    condition     = local.k8s_values_final.strategy.rollingUpdate.maxUnavailable == 1
    error_message = "RollingUpdate with maxSurge = 0 needs maxUnavailable >= 1, or the Deployment can never make progress: it may neither add a pod nor remove one."
  }

  # maxSurge = 0 bounds the pod count, not the overlap: the outgoing pod stops
  # counting once its ReplicaSet is scaled to zero, and goes on serving through
  # its preStop hook and shutdown budget while the incoming pod starts. The
  # plan has to say so, or the strategy reads as equivalent to Recreate.
  expect_failures = [check.rolling_update_still_overlaps_two_mains]
}

# The typed input is not the only way to select a strategy. n8n_extra_helm_values
# is merged after the module's values and Helm gives the later file precedence,
# so an overlay setting strategy.type must reach the same warning.
run "an_extra_values_overlay_cannot_select_rolling_update_silently" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      strategy:
        type: RollingUpdate
    YAML
  }

  assert {
    condition     = local.n8n_main_strategy_effective == "RollingUpdate"
    error_message = "An overlay setting strategy.type must decide the effective strategy, since Helm lets it win over the module's own values."
  }

  expect_failures = [check.rolling_update_still_overlaps_two_mains]
}

# In Helm an explicit null deletes rather than defaults. `strategy: null` in the
# overlay removes the module's Recreate from the merged values, and the
# Deployment falls back to Kubernetes' own RollingUpdate at maxSurge 25% --
# strictly worse than selecting RollingUpdate here, which at least pins the
# surge to 0. A coalesce over the value alone reads this as "not set" and stays
# quiet on the most dangerous configuration of the three.
run "an_overlay_deleting_the_strategy_still_warns" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      strategy: null
    YAML
  }

  assert {
    condition     = local.n8n_main_strategy_left_to_kubernetes
    error_message = "An overlay setting strategy: null deletes the module's value in Helm, which must be recognised as handing the strategy to Kubernetes rather than as leaving the input in force."
  }

  expect_failures = [check.rolling_update_still_overlaps_two_mains]
}

# Emptying just the type is the same deletion one level down.
run "an_overlay_nulling_the_strategy_type_still_warns" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      strategy:
        type: null
    YAML
  }

  assert {
    condition     = local.n8n_main_strategy_left_to_kubernetes
    error_message = "An overlay setting strategy.type: null empties the field, which must be recognised as handing the strategy to Kubernetes."
  }

  expect_failures = [check.rolling_update_still_overlaps_two_mains]
}

# The two deletions are not interchangeable. Nulling the whole key removes the
# rollingUpdate settings with it, so Kubernetes has nothing left to read and
# applies its own maxSurge of 25%. Nulling only the type leaves the siblings in
# the merged values, so the surge is whatever those siblings ask for. The check
# fires either way, but it must not tell the reader 25% when the overlay has
# named a different number.
run "nulling_the_strategy_type_is_distinguished_from_nulling_the_key" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      strategy:
        type: null
        rollingUpdate:
          maxSurge: 2
    YAML
  }

  assert {
    condition     = local.n8n_extra_deletes_strategy_type && !local.n8n_extra_deletes_strategy
    error_message = "Nulling strategy.type deletes only the type; the whole-key deletion must stay false so the diagnostic does not claim rollingUpdate was removed too."
  }

  assert {
    condition     = local.n8n_main_strategy_left_to_kubernetes
    error_message = "Either deletion still hands the strategy type to Kubernetes, so the check must fire for both."
  }

  expect_failures = [check.rolling_update_still_overlaps_two_mains]
}

# A strategy mapping that carries no type key is a merge rather than a
# deletion: Helm keeps the module's own type and only adds whatever else the
# overlay brought. Reading that as a deletion warns about a Deployment that is
# still on Recreate, and a warning that fires on a safe configuration is the
# fastest way to teach people to ignore it.
run "an_overlay_declaring_strategy_without_a_type_keeps_the_module_value" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      strategy: {}
    YAML
  }

  assert {
    condition     = local.n8n_main_strategy_effective == "Recreate"
    error_message = "An empty strategy mapping merges over nothing, so the module's own type must survive it."
  }

  assert {
    condition     = !local.n8n_main_strategy_left_to_kubernetes
    error_message = "An empty mapping is not an explicit null, so it must not be read as deleting the module's strategy."
  }
}

# Same merge one level down, with a sibling key present to show the mapping is
# genuinely non-empty and still leaves the type alone.
run "an_overlay_setting_only_rolling_update_fields_keeps_the_module_type" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      strategy:
        rollingUpdate:
          maxUnavailable: 1
    YAML
  }

  assert {
    condition     = local.n8n_main_strategy_effective == "Recreate"
    error_message = "A strategy mapping that never mentions type must leave the module's type in force."
  }

  assert {
    condition     = !local.n8n_main_strategy_left_to_kubernetes
    error_message = "A missing type key is an absence, not a deletion, so nothing is handed to Kubernetes here."
  }
}

# An overlay that says nothing about the strategy must leave the input in force.
run "an_unrelated_overlay_leaves_the_strategy_alone" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      podLabels:
        team: platform
    YAML
  }

  assert {
    condition     = local.n8n_main_strategy_effective == "Recreate"
    error_message = "An overlay that never mentions strategy must leave n8n_main_strategy deciding."
  }

  assert {
    condition     = !local.n8n_main_strategy_left_to_kubernetes
    error_message = "An absent strategy key is not a deletion; only an explicit null is."
  }
}

# The default must not trip that warning, or it fires on every deployment and
# becomes noise.
run "the_default_strategy_warns_about_nothing" {
  command = plan

  assert {
    condition     = local.k8s_values_final.strategy.type == "Recreate"
    error_message = "The main Deployment must default to Recreate, the only strategy that waits for the old main to be gone."
  }

  assert {
    condition     = !contains(keys(local.k8s_values_final.strategy), "rollingUpdate")
    error_message = "Recreate must not carry a rollingUpdate block; the Deployment API rejects it."
  }
}

run "the_main_strategy_rejects_a_surging_value" {
  command = plan

  variables {
    n8n_main_strategy = "OnDelete"
  }

  expect_failures = [var.n8n_main_strategy]
}

# ── The single main pod's disruption budget ───────────────────────────────────
# Through chart 1.10.0, the chart defaulted pdb.enabled to true at
# minAvailable = 1 and rendered it over the main Deployment, which this
# module pins to one replica: allowedDisruptions = 0 for the life of the
# deployment, so the node holding the main pod could never be drained and a
# Talos node upgrade stalled behind it. Chart 1.16.0 closed that structurally
# (n8n-io/n8n-hosting#228): templates/pdb.yaml now renders only when main runs
# more than one replica, which this module never does, so the object no
# longer renders at all regardless of this input; see the comment above
# local.k8s_values_pdb in locals.tf, and tests/scripts/check-n8n-chart.sh,
# which renders the real chart to prove
# it. The assertions below are on the values tree the module hands to Helm,
# which is as far as a mocked plan can see either way.
run "the_main_pdb_is_off_by_default" {
  command = plan

  assert {
    condition     = local.k8s_values_pdb.pdb.enabled == false
    error_message = "pdb.enabled must render false by default. Before chart 1.16.0 the chart's own default was true at minAvailable = 1, which against replicaCount = 1 blocked every voluntary eviction and wedged node drains; chart 1.16.0 stopped rendering the object at all for a single main, but the module still states its own default explicitly rather than leaning on the chart's."
  }

  assert {
    condition     = local.k8s_values_final.pdb.enabled == false
    error_message = "pdb must reach the final values tree. A fragment that is assembled and never merged is the defect class this suite exists to catch."
  }

  # The main pod is the only one the chart puts a PDB over, so this input has
  # to leave the worker and webhook tiers alone.
  assert {
    condition     = local.k8s_values_final.replicaCount == 1
    error_message = "The main Deployment must stay at one replica, which is what makes the chart's PDB gate (main replicas > 1) permanently unsatisfied and this input's default moot either way."
  }
}

run "the_main_pdb_can_be_turned_back_on" {
  command = plan

  variables {
    n8n_main_pdb_enabled = true
  }

  assert {
    condition     = local.k8s_values_final.pdb.enabled == true
    error_message = "n8n_main_pdb_enabled = true must reach the chart, or the escape hatch is accepted and discarded."
  }

  # Reaching the chart's values tree is as far as a mocked plan can prove.
  # Whether the chart then actually renders a PodDisruptionBudget for this
  # module's single-replica main (it does not, as of chart 1.16.0) is a Helm
  # template question a plan-time check cannot ask; tests/scripts/check-n8n-chart.sh
  # renders the real chart with this exact scenario to prove that half.
}

# The typed input is not the only way in. n8n_extra_helm_values is merged after
# the module's own values and Helm gives the later file precedence, so the
# overlay can render the same object.
run "the_extra_values_overlay_can_also_ask_for_the_pdb" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      pdb:
        enabled: true
        minAvailable: 1
    YAML
  }

  assert {
    condition     = try(yamldecode(var.n8n_extra_helm_values).pdb.enabled, false) == true
    error_message = "The overlay setting pdb.enabled = true must be visible at plan time."
  }
}

# The detection must not fire on overlays that say nothing about the PDB.
run "an_unrelated_extra_values_overlay_leaves_the_pdb_detection_quiet" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      podLabels:
        team: platform
    YAML
  }

  assert {
    condition     = try(yamldecode(var.n8n_extra_helm_values).pdb.enabled, false) != true
    error_message = "An overlay that never mentions pdb must not read as enabling it."
  }
}

# The tag is the one image key the module does NOT leave to the chart. Before
# chart 1.12.0, the chart's default was the floating `stable`, resolved per
# node at pull time under IfNotPresent; from 1.12.0 on, an empty tag resolves
# to the pinned chart's own appVersion instead, which is a fixed version but
# still not one this module's CHANGELOG controls. Either way, leaving this
# unset lets a chart bump (or, pre-1.12.0, a rescheduled pod) move the running
# n8n version with no plan, no apply and no operator in the loop.
run "the_image_tag_is_pinned_by_default" {
  command = plan

  # A bare version, for two reasons at once: handing the choice to the chart
  # resolves to its appVersion (or `stable` pre-1.12.0) rather than a version
  # this module's CHANGELOG tracks; and whenever n8n_task_runner_image_tag is
  # null (its default) the chart derives the runner sidecar's tag from this
  # one, so a tag n8nio/runners never published fails the pull on every
  # worker pod.
  assert {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.n8n_image_tag))
    error_message = "n8n_image_tag must default to a concrete, bare n8n version: null lets the chart's own default (its appVersion, or `stable` pre-1.12.0) apply instead, and a non-version tag makes the derived n8nio/runners sidecar tag unpullable."
  }

  assert {
    condition     = local.k8s_values_image.image.tag == var.n8n_image_tag
    error_message = "image.tag must carry n8n_image_tag into the chart, or the pinned default is accepted and then discarded while the pods run the chart's own default instead."
  }
}

# Handing the tag back to the chart stays supported, and has to keep rendering
# no tag key at all rather than an empty string.
run "a_null_image_tag_hands_the_choice_back_to_the_chart" {
  command = plan

  variables {
    n8n_image_tag = null
  }

  assert {
    condition     = !contains(keys(local.k8s_values_image.image), "tag")
    error_message = "image.tag must be omitted when n8n_image_tag is null, so the chart's own default applies rather than an empty tag reaching the pod spec."
  }
}

# A mirror of the stock image is a custom repository with the module's own
# pinned tag, and the runner fallback resolves correctly for it. The check
# block must stay silent there: a warning that fires on the module's own
# default configuration is one operators learn to ignore.
run "a_mirrored_repository_on_the_default_tag_needs_no_runner_tag" {
  command = plan

  variables {
    n8n_image_repository     = "registry.internal.example.com/n8nio/n8n"
    n8n_task_runners_enabled = true
  }

  assert {
    condition     = local.k8s_values_image.image.repository == "registry.internal.example.com/n8nio/n8n"
    error_message = "A mirrored repository must reach the chart alongside the module's pinned tag."
  }

  assert {
    condition     = !contains(keys(local.k8s_values_task_runners.taskRunners), "image")
    error_message = "taskRunners.image must stay unset on a mirror using the module's pinned version tag; the chart's fallback to the application tag is correct there."
  }
}

run "custom_node_loading_reaches_the_pods" {
  command = plan

  variables {
    n8n_custom_extensions_path = "/opt/n8n-nodes"
    n8n_image_repository       = "ghcr.io/example/n8n-with-nodes"
    n8n_image_tag              = "3.4.1-custom"
    n8n_task_runner_image_tag  = "3.4.1"
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_CUSTOM_EXTENSIONS", null) == "/opt/n8n-nodes")
    error_message = "n8n_custom_extensions_path must render N8N_CUSTOM_EXTENSIONS, or nodes baked into a custom image are never scanned."
  }
}

# The webhook sizing here is not incidental. The check block in scaling.tf
# refuses n8n_reinstall_missing_packages against the default webhook resources,
# because those are the ones that failed in practice when npm install runs
# inside the pod.
run "reinstalling_missing_packages_reaches_the_pods" {
  command = plan

  variables {
    n8n_reinstall_missing_packages = true
    n8n_webhook_cpu_request        = "800m"
    n8n_webhook_cpu_limit          = "1500m"
    n8n_webhook_memory_request     = "1Gi"
    n8n_webhook_memory_limit       = "2Gi"
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_REINSTALL_MISSING_PACKAGES", null) == "true")
    error_message = "n8n_reinstall_missing_packages must render N8N_REINSTALL_MISSING_PACKAGES when true."
  }
}

# F-083: check.webhook_resources_sized_for_reinstall_missing_packages
# interpolates all four webhook quantities and branches on this toggle, and
# Terraform evaluates a check's error_message alongside its condition rather
# than lazily on failure. Before nullable = false, an explicit null on any of
# the five aborted the plan from inside a block whose whole purpose is to
# warn without failing. The run proving the plan simply succeeds at the
# defaults, "explicit_nulls_on_webhook_resources_fall_back_to_defaults", now
# lives in
# tests/opentofu-gaps/nullable-variable-null-override-gap.tftest.hcl:
# OpenTofu v1.13.2's test runner does not fall an explicit `variables` block
# null on a nullable = false input back to its default the way `tofu`'s own
# documented language behaviour and real Terraform both do (see that file's
# header).

run "opentelemetry_reaches_the_pods_only_when_enabled" {
  command = plan

  variables {
    n8n_otel_enabled                   = true
    n8n_otel_exporter_otlp_endpoint    = "http://otel-collector:4318"
    n8n_otel_exporter_service_name     = "n8n"
    n8n_otel_traces_sample_rate        = 0.25
    n8n_otel_traces_include_node_spans = false
  }

  assert {
    condition = nonsensitive(length([
      for name in keys(local.n8n_env_shared) : name if startswith(name, "N8N_OTEL")
    ]) == 5)
    error_message = "Every non-null OpenTelemetry input must render its env var: the whole family was declared and validated while reaching nothing."
  }

  assert {
    condition = nonsensitive(alltrue([
      for pair in [
        ["N8N_OTEL_ENABLED", "true"],
        ["N8N_OTEL_EXPORTER_OTLP_ENDPOINT", "http://otel-collector:4318"],
        ["N8N_OTEL_EXPORTER_SERVICE_NAME", "n8n"],
        ["N8N_OTEL_TRACES_SAMPLE_RATE", "0.25"],
        ["N8N_OTEL_TRACES_INCLUDE_NODE_SPANS", "false"],
      ] : lookup(local.n8n_env_shared, pair[0], null) == pair[1]
    ]))
    error_message = "Each OpenTelemetry input must reach its own variable with its own value."
  }
}

# No variables here on purpose. The check block in n8n.tf already refuses any
# OTEL tuning input while the master switch is off, so the only reachable
# "disabled" state is the default one, and that is what this asserts.
run "opentelemetry_renders_nothing_when_off" {
  command = plan

  assert {
    condition = nonsensitive(length([
      for name in keys(local.n8n_env_shared) : name if startswith(name, "N8N_OTEL")
    ]) == 0)
    error_message = "No OpenTelemetry env var may render while n8n_otel_enabled is false: the SDK would be configured but never loaded."
  }
}

# ── Sidecars ──────────────────────────────────────────────────────────────────

run "a_sidecar_reaches_the_chart_in_kubernetes_spelling" {
  command = plan

  variables {
    n8n_extra_containers = [{
      name          = "log-shipper"
      image         = "ghcr.io/example/shipper:1.0.0"
      args          = ["--target", "loki:3100"]
      ports         = [{ name = "metrics", container_port = 9100 }]
      volume_mounts = [{ name = "logs", mount_path = "/var/log/n8n" }]
      resources     = { cpu_request = "50m", memory_limit = "128Mi" }
    }]
  }

  assert {
    condition     = local.k8s_values_containers.extraContainers[0].name == "log-shipper"
    error_message = "n8n_extra_containers must render extraContainers."
  }

  assert {
    condition     = local.k8s_values_containers.extraContainers[0].ports[0].containerPort == 9100
    error_message = "container_port must be translated to containerPort: the chart passes values through to the pod spec unchanged, so a snake_case key would be dropped by the API server."
  }

  assert {
    condition     = local.k8s_values_containers.extraContainers[0].volumeMounts[0].mountPath == "/var/log/n8n"
    error_message = "mount_path must be translated to mountPath."
  }

  # Only the two corners the caller set. A null request is rejected by the API
  # server, where an absent one inherits the namespace default, so the empty
  # halves have to be omitted rather than rendered.
  assert {
    condition = (
      length(local.k8s_values_containers.extraContainers[0].resources.requests) == 1 &&
      local.k8s_values_containers.extraContainers[0].resources.requests["cpu"] == "50m" &&
      length(local.k8s_values_containers.extraContainers[0].resources.limits) == 1 &&
      local.k8s_values_containers.extraContainers[0].resources.limits["memory"] == "128Mi"
    )
    error_message = "Sidecar resources must render only the corners the caller set."
  }
}

run "an_init_container_reaches_the_chart" {
  command = plan

  variables {
    n8n_extra_init_containers = [{
      name    = "fetch-ca"
      image   = "curlimages/curl:8.9.0"
      command = ["sh", "-c", "true"]
    }]
  }

  assert {
    condition     = local.k8s_values_containers.extraInitContainers[0].name == "fetch-ca"
    error_message = "n8n_extra_init_containers must render extraInitContainers."
  }
}

run "the_container_keys_stay_absent_by_default" {
  command = plan

  assert {
    condition     = length(keys(local.k8s_values_containers)) == 0
    error_message = "extraContainers and extraInitContainers must be omitted entirely when no sidecar is declared, so the chart's own defaults apply and `helm get values` stays readable."
  }
}

# ── PgBouncer pooler ──────────────────────────────────────────────────────────

run "the_pooler_is_off_by_default" {
  command = plan

  # A pooler is a second thing to run. A deployment whose worker tier never
  # leaves single digits does not need one, and defaulting it on would create
  # two PgBouncer pods for every caller who never reads this input.
  assert {
    condition     = var.cnpg_pooler_enabled == false
    error_message = "cnpg_pooler_enabled must default to false."
  }

  assert {
    condition     = length(kubectl_manifest.cnpg_pooler) == 0
    error_message = "No Pooler should be planned while cnpg_pooler_enabled is false."
  }
}

run "postgres_host_is_the_cluster_when_no_pooler" {
  command = plan

  assert {
    condition     = can(regex("-pg-rw", local.k8s_pg_host))
    error_message = "Without a pooler, n8n must connect to the CNPG rw Service; got: ${local.k8s_pg_host}"
  }
}

run "enabling_the_pooler_plans_one_and_moves_the_host" {
  command = plan

  variables {
    cnpg_pooler_enabled       = true
    db_postgresdb_ssl_enabled = false
  }

  assert {
    condition     = length(kubectl_manifest.cnpg_pooler) == 1
    error_message = "Expected exactly one Pooler when cnpg_pooler_enabled = true."
  }

  # The host moving is the whole contract. Everything downstream (the helm
  # values tree, the backing_services output, the smoke test) reads
  # local.k8s_pg_host, so this one assertion covers all of them.
  # Asserted against the Service name rather than local.cnpg_pooler_host, which
  # is what k8s_pg_host is defined as on this branch: comparing them confirms
  # the branch was taken and nothing about the host it produces.
  assert {
    condition     = startswith(local.k8s_pg_host, "n8n-pg-pooler-rw.")
    error_message = "n8n must connect to the Pooler Service when one is enabled; got: ${local.k8s_pg_host}"
  }
}

run "the_pooler_needs_the_cnpg_backend" {
  command = plan

  variables {
    cnpg_pooler_enabled       = true
    db_postgresdb_ssl_enabled = false
    postgres_backend          = "external"
    db_host                   = "postgres.example.com"
    db_password               = "s3cret-not-real"
  }

  # A Pooler attaches to a CNPG Cluster. On the external path there is none, so
  # the input would silently do nothing rather than fail, and the caller would
  # be left believing they had pooling.
  expect_failures = [var.cnpg_pooler_enabled]
}

run "the_pooler_refuses_to_run_with_tls_on" {
  command = plan

  variables {
    cnpg_pooler_enabled       = true
    db_postgresdb_ssl_enabled = true
  }

  # PgBouncer serves clients in plaintext and encrypts its own leg upstream.
  # Left true, n8n negotiates TLS against a listener that does not speak it and
  # the error names a connection failure with nothing pointing at the pooler.
  # Cheaper to refuse at plan time.
  expect_failures = [var.cnpg_pooler_enabled]
}

run "pooler_sizing_inputs_reject_nonsense" {
  command = plan

  variables {
    cnpg_pooler_enabled       = true
    db_postgresdb_ssl_enabled = false
    cnpg_pooler_instances     = 0
  }

  # Zero instances is a Pooler that exists in the API and answers nothing,
  # while n8n's DB host now points at its Service.
  expect_failures = [var.cnpg_pooler_instances]
}

run "the_pool_mode_is_constrained" {
  command = plan

  variables {
    cnpg_pooler_enabled       = true
    db_postgresdb_ssl_enabled = false
    cnpg_pooler_mode          = "transactional"
  }

  # PgBouncer takes transaction, session or statement. A near-miss like this
  # one is rejected by PgBouncer at startup, several minutes and one CrashLoop
  # after apply.
  expect_failures = [var.cnpg_pooler_mode]
}

run "transaction_mode_is_the_default_because_session_solves_nothing" {
  command = plan

  # Session mode holds a server connection for the life of the client session.
  # n8n's TypeORM pool is long-lived, so session mode reproduces the original
  # connection count exactly and the pooler buys nothing.
  assert {
    condition     = var.cnpg_pooler_mode == "transaction"
    error_message = "cnpg_pooler_mode must default to \"transaction\"; session mode does not decouple client count from server connections."
  }
}

# PgBouncer's "statement" mode forbids multi-statement transactions. n8n runs
# its TypeORM migrations inside one at every boot, so the mode is not a
# trade-off here, it is a release that cannot start. Refused at plan time
# rather than discovered in a migration crash loop.
run "cnpg_pooler_mode_rejects_statement" {
  command = plan

  variables {
    cnpg_pooler_mode = "statement"
  }

  expect_failures = [var.cnpg_pooler_mode]
}

# The pooler's whole job is to make pod count stop driving the connection
# budget, which it does by making pool_size x instances the entirety of what
# Postgres sees. Sizing that product past the Cluster's own max_connections
# recreates the exhaustion one hop upstream, where it reads as a PgBouncer
# problem rather than a Postgres one.
run "cnpg_pooler_pool_budget_rejects_oversubscription" {
  command = plan

  variables {
    postgres_backend          = "cnpg"
    cnpg_pooler_enabled       = true
    db_postgresdb_ssl_enabled = false
    cnpg_pooler_instances     = 4
    cnpg_pooler_pool_size     = 50
  }

  expect_failures = [var.cnpg_pooler_pool_size]
}

# The same product at the default instance count is inside the budget, so the
# validation has to let it through: a guard that rejects the documented default
# is worse than no guard.
run "cnpg_pooler_pool_budget_allows_the_defaults" {
  command = plan

  variables {
    postgres_backend          = "cnpg"
    cnpg_pooler_enabled       = true
    db_postgresdb_ssl_enabled = false
  }

  assert {
    condition     = var.cnpg_pooler_pool_size * var.cnpg_pooler_instances == 50
    error_message = "The documented default is 25 x 2 = 50 real connections; got ${var.cnpg_pooler_pool_size * var.cnpg_pooler_instances}."
  }
}

# The pooler budget is derived from cnpg_max_connections rather than from a
# literal copied out of postgres_cnpg.tf, so the two cannot drift and a caller
# who needs a larger pool has a way to get one. Same product the run above
# rejects at the default limit, accepted once the limit moves.
run "cnpg_pooler_pool_budget_follows_max_connections" {
  command = plan

  variables {
    postgres_backend          = "cnpg"
    cnpg_pooler_enabled       = true
    db_postgresdb_ssl_enabled = false
    cnpg_max_connections      = 400
    cnpg_pooler_instances     = 4
    cnpg_pooler_pool_size     = 50
  }

  assert {
    condition     = var.cnpg_pooler_pool_size * var.cnpg_pooler_instances <= floor(var.cnpg_max_connections * 0.75)
    error_message = "200 real connections must fit inside three quarters of a 400 limit."
  }
}

# And the limit the validation is measured against is the one the Cluster
# actually runs. Without this the input could be validated against a number the
# manifest never receives, which is the drift the derivation exists to prevent,
# reintroduced one layer down.
run "cnpg_cluster_renders_the_configured_max_connections" {
  command = plan

  variables {
    postgres_backend     = "cnpg"
    cnpg_max_connections = 321
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.postgresql.parameters.max_connections == "321"
    error_message = "The CNPG Cluster must run the cnpg_max_connections it was given; got ${yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.postgresql.parameters.max_connections}."
  }
}

# Postgres will not start with max_connections above its own ceiling, and the
# value goes straight into the Cluster spec, so without this the plan succeeds
# and the database is what refuses.
run "cnpg_max_connections_rejects_a_value_postgres_cannot_take" {
  command = plan

  variables {
    cnpg_max_connections = 262144
  }

  expect_failures = [var.cnpg_max_connections]
}

# ── Postgres connection budget advisory ───────────────────────────────────────
# postgres_connection_budget_check_enabled defaults false. Set oversized
# ceilings (10 x (1 + 50 + 8) = 590, far past cnpg_max_connections' default of
# 200) and prove the plan still succeeds with the toggle untouched: the check
# must be silent by default, not merely coincidentally fitting.
run "postgres_connection_budget_check_stays_silent_by_default" {
  command = plan

  variables {
    n8n_worker_keda_max_replicas = 50
  }
}

# Enabled, the same oversized ceiling against the cnpg path's known value
# (cnpg_max_connections, default 200) must warn: 10 x (1 + 20 + 8) = 290 > 200.
run "postgres_connection_budget_check_warns_when_ceilings_exceed_cnpg_max_connections" {
  command = plan

  variables {
    postgres_connection_budget_check_enabled = true
    n8n_worker_keda_max_replicas             = 20
  }

  expect_failures = [check.postgres_pool_size_fits_known_max_connections]
}

# Enabled with ceilings that fit (10 x (1 + 5 + 8) = 140 <= 200) must draw no
# warning.
run "postgres_connection_budget_check_passes_when_ceilings_fit" {
  command = plan

  variables {
    postgres_connection_budget_check_enabled = true
    n8n_worker_keda_max_replicas             = 5
  }
}

# Exact boundary: db_postgresdb_pool_size x (1 + worker + webhook) landing
# exactly on cnpg_max_connections' default of 200 (1 x (1 + 100 + 99) = 200)
# must not fire. The comparison is <=, so "fits" includes the limit itself.
run "postgres_connection_budget_check_stays_silent_exactly_at_the_limit" {
  command = plan

  variables {
    postgres_connection_budget_check_enabled = true
    db_postgresdb_pool_size                  = 1
    n8n_worker_keda_max_replicas             = 100
    n8n_webhook_hpa_max_replicas             = 99
  }
}

# One connection past the same limit (1 x (1 + 100 + 100) = 201) must fire.
# Paired with the previous run, this pins the inclusive boundary in both
# directions so an off-by-one in the comparison operator cannot pass silently.
run "postgres_connection_budget_check_warns_one_over_the_limit" {
  command = plan

  variables {
    postgres_connection_budget_check_enabled = true
    db_postgresdb_pool_size                  = 1
    n8n_worker_keda_max_replicas             = 100
    n8n_webhook_hpa_max_replicas             = 100
  }

  expect_failures = [check.postgres_pool_size_fits_known_max_connections]
}

# On the external path the module manages nothing on the server, so the known
# value falls back to PostgreSQL's own stock default of 100. The module's own
# default ceilings (10 x (1 + 10 + 8) = 190) already exceed that, which is
# exactly why the toggle defaults false.
run "postgres_connection_budget_check_uses_the_stock_default_on_the_external_path" {
  command = plan

  variables {
    postgres_connection_budget_check_enabled = true
    postgres_backend                         = "external"
    db_host                                  = "postgres.internal.example.com"
    db_password                              = "not-a-real-password"
  }

  expect_failures = [check.postgres_pool_size_fits_known_max_connections]
}

# Behind the pooler, pod count stops being a term in the connection
# arithmetic (the Pooler sets the real connection count instead), so the
# model does not apply and the check must stay silent even against ceilings
# that would otherwise warn.
run "postgres_connection_budget_check_stays_silent_behind_the_pooler" {
  command = plan

  variables {
    postgres_connection_budget_check_enabled = true
    cnpg_pooler_enabled                      = true
    db_postgresdb_ssl_enabled                = false
    n8n_worker_keda_max_replicas             = 20
  }
}

# Upstream's supported tags name the image type and distribution, and the bare
# major it defaults to here is the deprecated spelling. Rejecting the supported
# form would leave the module on the tags that are going away.
run "cnpg_postgres_image_tag_accepts_a_qualified_upstream_tag" {
  command = plan

  variables {
    cnpg_postgres_image_tag = "16.10-minimal-trixie"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.imageName == "ghcr.io/cloudnative-pg/postgresql:16.10-minimal-trixie"
    error_message = "The tag is interpolated into imageName verbatim, whatever shape it is."
  }
}

# A registry or a digest in this input produces an imageName that resolves to
# something other than what it reads as, which is a pull failure at run time
# rather than a plan error.
run "cnpg_postgres_image_tag_rejects_a_digest" {
  command = plan

  variables {
    cnpg_postgres_image_tag = "16.10@sha256:0000000000000000000000000000000000000000000000000000000000000000"
  }

  expect_failures = [var.cnpg_postgres_image_tag]
}

# A dot is a separator between suffix segments here, never a segment of its
# own. Both spellings below are well-formed image references that a registry
# would accept the shape of and then fail to resolve, which surfaces as
# ImagePullBackOff on the Postgres pod rather than as anything at plan time.
# The validation is deliberately narrower than the reference grammar so that
# the typo stops here instead.
run "cnpg_postgres_image_tag_rejects_a_stray_dot" {
  command = plan

  variables {
    cnpg_postgres_image_tag = "16.10-."
  }

  expect_failures = [var.cnpg_postgres_image_tag]
}

run "cnpg_postgres_image_tag_rejects_a_doubled_dot" {
  command = plan

  variables {
    cnpg_postgres_image_tag = "16.10-minimal..trixie"
  }

  expect_failures = [var.cnpg_postgres_image_tag]
}

# 128 characters is the limit the reference grammar puts on a tag. A longer one
# is not a pull that fails but a reference that never parses: the pod reports
# InvalidImageName, no registry is contacted, and nothing points back here.
run "cnpg_postgres_image_tag_rejects_one_past_the_length_limit" {
  command = plan

  variables {
    cnpg_postgres_image_tag = "16.10-${join("", [for i in range(123) : "a"])}"
  }

  expect_failures = [var.cnpg_postgres_image_tag]
}

# The same tag one character shorter is accepted, so the guard is a boundary
# rather than a ceiling that also catches what it should let through.
run "cnpg_postgres_image_tag_accepts_the_longest_legal_tag" {
  command = plan

  variables {
    cnpg_postgres_image_tag = "16.10-${join("", [for i in range(122) : "a"])}"
  }

  assert {
    condition     = length(var.cnpg_postgres_image_tag) == 128
    error_message = "This run exists to pin the boundary at exactly 128 characters; if the string is not that long it is testing nothing."
  }
}

# ── Binary data mode ──────────────────────────────────────────────────────────

# The output used to be the string "filesystem" regardless of configuration,
# which was wrong on the default path: the module always runs queue mode, and
# n8n puts binary data in Postgres there unless told otherwise. See issue #18.
run "binary_storage_output_reports_database_by_default" {
  command = plan

  assert {
    condition     = output.backing_services.binary_storage == "database"
    error_message = "With no binary data configuration the module leaves n8n at its queue-mode default, which is database; got ${output.backing_services.binary_storage}."
  }
}

# Database mode renders nothing. Emitting N8N_DEFAULT_BINARY_DATA_MODE=database
# would only restate n8n's own default while claiming a name a caller may be
# setting through n8n_extra_env.
run "binary_data_database_mode_emits_no_env" {
  command = plan

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_DEFAULT_BINARY_DATA_MODE") && !contains(keys(local.n8n_env_shared), "N8N_STORAGE_PATH"))
    error_message = "Database mode must not render N8N_DEFAULT_BINARY_DATA_MODE or N8N_STORAGE_PATH."
  }
}

# Filesystem mode renders the mode and the path together. The path is the half
# people miss: without it n8n writes under its own default rather than the
# volume that was mounted, which loses data exactly as quietly as no mount.
run "binary_data_filesystem_mode_emits_mode_and_path" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_binary_data_path = "/opt/n8n-shared"

    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]

    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
  }

  # The mode is a configMapKeyRef rather than a literal: chart 2.0 refuses the
  # literal in queue mode. See filesystem_binary_data_mode_is_a_configmap_reference_not_a_literal
  # for the reference and its ConfigMap.
  assert {
    condition     = nonsensitive(contains(keys(local.n8n_env_shared), "N8N_DEFAULT_BINARY_DATA_MODE"))
    error_message = "Filesystem mode must render N8N_DEFAULT_BINARY_DATA_MODE."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_STORAGE_PATH", null) == "/opt/n8n-shared/storage")
    error_message = "Filesystem mode must render N8N_STORAGE_PATH under n8n_binary_data_path."
  }

  assert {
    condition     = output.backing_services.binary_storage == "filesystem"
    error_message = "The output must follow the configured mode; got ${output.backing_services.binary_storage}."
  }
}

# The whole point of the guard. Filesystem mode with no shared mount gives each
# pod its own empty directory, and in queue mode the pod that writes a payload
# is rarely the pod that reads it back. Nothing errors at runtime, which is why
# this has to error at plan.
run "binary_data_filesystem_mode_requires_a_mount" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
  }

  expect_failures = [var.n8n_binary_data_mode]
}

# A read-only mount is not a place to write payloads to, and the pods would
# fail at the first binary rather than at plan.
run "binary_data_filesystem_mode_rejects_a_read_only_mount" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_binary_data_path = "/opt/n8n-shared"

    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]

    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = true
    }]
  }

  expect_failures = [var.n8n_binary_data_mode]
}

# The mode is reachable one way, and it is the checked one. Left open through
# n8n_extra_env, filesystem mode skipped the shared-mount validation, skipped
# N8N_STORAGE_PATH, and still reported "filesystem" while the pods wrote to
# per-pod local disk: the guard two runs up, bypassed by the other door.
run "binary_data_mode_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_DEFAULT_BINARY_DATA_MODE", value = "filesystem" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

# Same for the path, and for the secret-backed input, which shares the reserved
# list. A mode supplied from a Secret is invisible at plan, so the output could
# not have followed it even if the guard did.
run "binary_data_path_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_STORAGE_PATH", value = "/opt/n8n-shared/storage" },
    ]
  }

  expect_failures = [var.n8n_extra_env]
}

run "binary_data_mode_is_rejected_from_extra_env_from_secret" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [{
      name        = "N8N_DEFAULT_BINARY_DATA_MODE"
      secret_name = "whatever"
      secret_key  = "mode"
    }]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

# The third door onto the same setting, and a closed one: config.extraEnv is one
# of the env lists chart 2.0 retired. The chart fails the render on it outright
# (n8n.retiredKeys), so a caller who kept an overlay written for chart 1.x finds
# out at the apply, after the plan said yes; this validation moves that to plan
# time and names the replacement. A single variable under env.shared is the
# overlay form that still works, see extra_helm_values_still_reaches_everything_else.
run "extra_helm_values_may_not_replace_the_env_list" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      config:
        extraEnv:
          - name: N8N_DEFAULT_BINARY_DATA_MODE
            value: filesystem
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}
run "extra_helm_values_may_not_override_queue_mode_or_task_runner_topology" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      queueMode:
        enabled: false
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "extra_helm_values_may_not_override_task_runner_enablement" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      taskRunners:
        enabled: false
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

# Other chart knobs remain in the escape hatch. Only queueMode.enabled and
# taskRunners.enabled are reserved because the module owns those topology bits.
#
# No assert, deliberately. The guard is a variable validation, so an overlay it
# over-reached on would fail the plan and fail this run: the run completing is
# the assertion, and anything written in an assert block here would be
# restating the inputs above rather than checking an outcome.
run "extra_helm_values_still_reaches_everything_else" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      env:
        shared:
          N8N_DEFAULT_LOCALE: de
      podAnnotations:
        example.com/owner: platform
    YAML
  }
}


# ── n8n_extra_ca_pem ─────────────────────────────────────────────────────────
# Ported from the AWS sibling (n8n-io/terraform-aws-n8n#202). Emission is
# proven against local.k8s_values_volumes/config/pod_annotations here;
# tests/scripts/check-n8n-chart.sh proves the real chart accepts the shape on
# all three pod types and keeps it off the task-runner sidecar.

run "n8n_extra_ca_pem_is_null_by_default_and_emits_nothing" {
  command = plan

  assert {
    condition     = length(local.k8s_values_volumes.extraVolumes) == 0 && length(local.k8s_values_volumes.extraVolumeMounts) == 0
    error_message = "With n8n_extra_ca_pem unset, no ca-bundle volume or mount should be rendered."
  }

  assert {
    condition     = length(local.n8n_ca_bundle_env) == 0
    error_message = "With n8n_extra_ca_pem unset, NODE_EXTRA_CA_CERTS must not be rendered."
  }

  assert {
    condition     = length(local.k8s_values_pod_annotations) == 0
    error_message = "With n8n_extra_ca_pem unset and valkey_password_rotation_roll_enabled at its default (false), no podAnnotations should be rendered."
  }
}

run "n8n_extra_ca_pem_reaches_the_chart" {
  command = plan

  variables {
    n8n_extra_ca_pem = <<-PEM
      -----BEGIN CERTIFICATE-----
      MIIBtest1234567890aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      -----END CERTIFICATE-----
    PEM
  }

  assert {
    condition = contains(
      local.k8s_values_volumes.extraVolumes,
      {
        name = "ca-bundle"
        secret = {
          secretName = "n8n-ca-bundle-secret"
          items      = [{ key = "ca.crt", path = "ca.crt" }]
        }
      }
    )
    error_message = "n8n_extra_ca_pem must render the ca-bundle volume."
  }

  assert {
    condition = contains(
      local.k8s_values_volumes.extraVolumeMounts,
      {
        name      = "ca-bundle"
        mountPath = "/etc/n8n-certs/ca-bundle.crt"
        subPath   = "ca.crt"
        readOnly  = true
      }
    )
    error_message = "n8n_extra_ca_pem must render the ca-bundle mount read-only at /etc/n8n-certs/ca-bundle.crt."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "NODE_EXTRA_CA_CERTS", null) == "/etc/n8n-certs/ca-bundle.crt")
    error_message = "n8n_extra_ca_pem must set NODE_EXTRA_CA_CERTS to the mounted path."
  }

  # The runner sidecar is a separate container the volume and mount never reach,
  # so it must not be pointed at a file it cannot read.
  assert {
    condition     = !contains(keys(local.n8n_env_task_runner), "NODE_EXTRA_CA_CERTS")
    error_message = "NODE_EXTRA_CA_CERTS must stay out of env.taskRunner: the sidecar does not mount the bundle."
  }

  assert {
    condition     = local.k8s_values_pod_annotations.podAnnotations["checksum/extra-ca"] == sha256("${trimspace(var.n8n_extra_ca_pem)}\n")
    error_message = "The checksum/extra-ca pod annotation must be the sha256 of the (trimmed) PEM, so a changed PEM rolls the pods."
  }
}

run "n8n_extra_ca_pem_checksum_changes_with_the_pem" {
  command = plan

  variables {
    n8n_extra_ca_pem = <<-PEM
      -----BEGIN CERTIFICATE-----
      MIIBdifferent0987654321bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
      -----END CERTIFICATE-----
    PEM
  }

  # The checksum is a pure function of this run's own PEM (sha256 of the
  # trimmed content, matching local.n8n_ca_bundle_pem), recomputed at every
  # plan rather than cached from a prior apply. Proving it matches the formula
  # here, against a PEM that differs from the one in the run above, is what
  # shows a changed PEM produces a changed annotation and so rolls the pods.
  assert {
    condition     = local.k8s_values_pod_annotations.podAnnotations["checksum/extra-ca"] == sha256("${trimspace(var.n8n_extra_ca_pem)}\n")
    error_message = "The checksum/extra-ca pod annotation must track this run's own PEM."
  }
}

run "n8n_extra_ca_pem_rejects_a_missing_certificate" {
  command = plan

  variables {
    n8n_extra_ca_pem = "not a certificate"
  }

  expect_failures = [var.n8n_extra_ca_pem]
}

run "n8n_extra_ca_pem_rejects_a_private_key" {
  command = plan

  variables {
    n8n_extra_ca_pem = <<-PEM
      -----BEGIN CERTIFICATE-----
      MIIBtest1234567890aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      -----END CERTIFICATE-----
      -----BEGIN PRIVATE KEY-----
      MIIBtest1234567890aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      -----END PRIVATE KEY-----
    PEM
  }

  expect_failures = [var.n8n_extra_ca_pem]
}

run "n8n_extra_ca_pem_reserves_the_ca_bundle_volume_name_while_set" {
  command = plan

  variables {
    n8n_extra_ca_pem = <<-PEM
      -----BEGIN CERTIFICATE-----
      MIIBtest1234567890aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      -----END CERTIFICATE-----
    PEM
    n8n_extra_volumes = [{
      name       = "ca-bundle"
      config_map = { name = "my-own-ca" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "ca-bundle"
      mount_path = "/etc/my-own-ca"
      read_only  = true
    }]
  }

  expect_failures = [var.n8n_extra_ca_pem]
}

# The same name is accepted when n8n_extra_ca_pem is unset: the reservation is
# conditional, not permanent, so this is the same configuration the
# "extra_volumes_reach_the_chart" run elsewhere in this file already exercises.
run "ca_bundle_volume_name_is_free_when_n8n_extra_ca_pem_is_unset" {
  command = plan

  variables {
    n8n_extra_volumes = [{
      name       = "ca-bundle"
      config_map = { name = "my-own-ca" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "ca-bundle"
      mount_path = "/etc/my-own-ca"
      read_only  = true
    }]
  }

  assert {
    condition     = length(local.k8s_values_volumes.extraVolumes) == 1
    error_message = "A caller-owned \"ca-bundle\" volume must be accepted when n8n_extra_ca_pem is not set."
  }
}

run "n8n_extra_ca_pem_reserves_the_mount_path_while_set" {
  command = plan

  variables {
    n8n_extra_ca_pem = <<-PEM
      -----BEGIN CERTIFICATE-----
      MIIBtest1234567890aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      -----END CERTIFICATE-----
    PEM
    n8n_extra_volumes = [{
      name   = "my-ca"
      secret = { secret_name = "my-own-ca-secret" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "my-ca"
      mount_path = "/etc/n8n-certs/ca-bundle.crt"
      read_only  = true
    }]
  }

  expect_failures = [var.n8n_extra_ca_pem]
}

run "n8n_extra_ca_pem_reserves_node_extra_ca_certs_in_extra_env_while_set" {
  command = plan

  variables {
    n8n_extra_ca_pem = <<-PEM
      -----BEGIN CERTIFICATE-----
      MIIBtest1234567890aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      -----END CERTIFICATE-----
    PEM
    n8n_extra_env = [
      { name = "NODE_EXTRA_CA_CERTS", value = "/somewhere/else.crt" },
    ]
  }

  expect_failures = [var.n8n_extra_ca_pem]
}

run "n8n_extra_ca_pem_reserves_node_extra_ca_certs_in_extra_env_from_secret_while_set" {
  command = plan

  variables {
    n8n_extra_ca_pem = <<-PEM
      -----BEGIN CERTIFICATE-----
      MIIBtest1234567890aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      -----END CERTIFICATE-----
    PEM
    n8n_extra_env_from_secret = [{
      name        = "NODE_EXTRA_CA_CERTS"
      secret_name = "caller-ca-secret"
      secret_key  = "path"
    }]
  }

  expect_failures = [var.n8n_extra_ca_pem]
}

# NODE_EXTRA_CA_CERTS is free to use through n8n_extra_env when
# n8n_extra_ca_pem is unset, same conditional-reservation shape as the volume
# name and mount path above: a caller may mount their own bundle entirely
# through the generic escape hatches without ever touching this input.
run "node_extra_ca_certs_is_free_in_extra_env_when_n8n_extra_ca_pem_is_unset" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "NODE_EXTRA_CA_CERTS", value = "/opt/my-ca/bundle.crt" },
    ]
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "NODE_EXTRA_CA_CERTS", null) == "/opt/my-ca/bundle.crt")
    error_message = "NODE_EXTRA_CA_CERTS must reach the chart via n8n_extra_env when n8n_extra_ca_pem is not set."
  }
}

# ── DNS-name validation: n8n_domain / n8n_additional_domains ─────────────────
# The regex used to be a single character class that admitted "a--b..com": no
# per-label structure, so a doubled dot or a hyphen-only label passed. These
# cover the shapes the tightened grammar now rejects, and that a legitimate
# name with hyphens still passes.

run "n8n_domain_rejects_a_doubled_dot" {
  command = plan

  variables {
    n8n_domain = "n8n..example.com"
  }

  expect_failures = [var.n8n_domain]
}

run "n8n_domain_rejects_a_label_starting_with_a_hyphen" {
  command = plan

  variables {
    n8n_domain = "-n8n.example.com"
  }

  expect_failures = [var.n8n_domain]
}

run "n8n_domain_rejects_a_label_ending_with_a_hyphen" {
  command = plan

  variables {
    n8n_domain = "n8n-.example.com"
  }

  expect_failures = [var.n8n_domain]
}

run "n8n_domain_rejects_a_label_over_63_characters" {
  command = plan

  variables {
    n8n_domain = "${join("", [for i in range(64) : "a"])}.example.com"
  }

  expect_failures = [var.n8n_domain]
}

run "n8n_domain_accepts_internal_hyphens" {
  command = plan

  variables {
    n8n_domain = "n8n-prod.example.com"
  }

  assert {
    condition     = var.n8n_domain == "n8n-prod.example.com"
    error_message = "A hyphen inside a label, away from its edges, must still be accepted."
  }
}

run "n8n_additional_domains_rejects_a_doubled_dot" {
  command = plan

  variables {
    n8n_additional_domains = ["hooks..example.com"]
  }

  expect_failures = [var.n8n_additional_domains]
}

run "n8n_additional_domains_rejects_a_label_over_63_characters" {
  command = plan

  variables {
    n8n_additional_domains = ["${join("", [for i in range(64) : "a"])}.example.com"]
  }

  expect_failures = [var.n8n_additional_domains]
}


# ── V8 heap tuning: n8n_node_max_old_space_size_mb ───────────────────────────

run "node_max_old_space_size_omits_node_options_by_default" {
  command = plan

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "NODE_OPTIONS"))
    error_message = "With n8n_node_max_old_space_size_mb left null, no NODE_OPTIONS entry should render at all."
  }
}

run "node_max_old_space_size_renders_the_flag" {
  command = plan

  variables {
    n8n_node_max_old_space_size_mb = 3072
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "NODE_OPTIONS", null) == "--max-old-space-size=3072")
    error_message = "n8n_node_max_old_space_size_mb must render NODE_OPTIONS=--max-old-space-size=<value> in env.shared."
  }
}

run "node_max_old_space_size_rejects_below_256" {
  command = plan

  variables {
    n8n_node_max_old_space_size_mb = 128
  }

  expect_failures = [var.n8n_node_max_old_space_size_mb]
}

run "node_max_old_space_size_rejects_a_fractional_value" {
  command = plan

  variables {
    n8n_node_max_old_space_size_mb = 3072.5
  }

  expect_failures = [var.n8n_node_max_old_space_size_mb]
}

# NODE_OPTIONS is reserved in n8n_extra_env only while the tuning input is set:
# with it null there is nothing of the module's for a caller's own NODE_OPTIONS
# (unrelated flags) to clobber.
run "node_options_is_free_in_extra_env_when_the_tuning_input_is_unset" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "NODE_OPTIONS", value = "--enable-source-maps" }]
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "NODE_OPTIONS", null) == "--enable-source-maps")
    error_message = "With n8n_node_max_old_space_size_mb null, NODE_OPTIONS must be free for n8n_extra_env to set."
  }
}

run "node_options_is_reserved_in_extra_env_once_the_tuning_input_is_set" {
  command = plan

  variables {
    n8n_node_max_old_space_size_mb = 2048
    n8n_extra_env                  = [{ name = "NODE_OPTIONS", value = "--enable-source-maps" }]
  }

  expect_failures = [var.n8n_extra_env]
}


# ── Credential overwrites: n8n_credentials_overwrite_secret_ref ──────────────

run "credentials_overwrite_renders_no_volume_by_default" {
  command = plan

  assert {
    condition     = length([for v in local.k8s_values_volumes.extraVolumes : v if v.name == "credentials-overwrite"]) == 0
    error_message = "With n8n_credentials_overwrite_secret_ref null, no credentials-overwrite volume should render."
  }

  assert {
    condition     = length(local.n8n_credentials_overwrite_env) == 0
    error_message = "With n8n_credentials_overwrite_secret_ref null, no CREDENTIALS_OVERWRITE_DATA_FILE entry should render."
  }
}

run "credentials_overwrite_reaches_the_rendered_values" {
  command = plan

  variables {
    n8n_credentials_overwrite_secret_ref = {
      name = "n8n-credentials-overwrite"
    }
  }

  assert {
    condition = one([
      for v in local.k8s_values_volumes.extraVolumes : v if v.name == "credentials-overwrite"
    ]).secret.secretName == "n8n-credentials-overwrite"
    error_message = "n8n_credentials_overwrite_secret_ref.name must reach the rendered Secret volume."
  }

  assert {
    condition = one([
      for v in local.k8s_values_volumes.extraVolumes : v if v.name == "credentials-overwrite"
    ]).secret.items[0].key == "credentials-overwrite.json"
    error_message = "key must default to \"credentials-overwrite.json\"."
  }

  assert {
    condition = one([
      for m in local.k8s_values_volumes.extraVolumeMounts : m if m.name == "credentials-overwrite"
    ]).mountPath == "/etc/n8n/credentials-overwrite"
    error_message = "The mount path must be /etc/n8n/credentials-overwrite."
  }

  assert {
    condition = one([
      for m in local.k8s_values_volumes.extraVolumeMounts : m if m.name == "credentials-overwrite"
    ]).readOnly == true
    error_message = "The credentials-overwrite mount must be read-only."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "CREDENTIALS_OVERWRITE_DATA_FILE", null) == "/etc/n8n/credentials-overwrite/credentials-overwrite.json")
    error_message = "CREDENTIALS_OVERWRITE_DATA_FILE must point at the mounted file path."
  }
}

run "credentials_overwrite_honors_a_custom_key" {
  command = plan

  variables {
    n8n_credentials_overwrite_secret_ref = {
      name = "n8n-credentials-overwrite"
      key  = "overwrite.json"
    }
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "CREDENTIALS_OVERWRITE_DATA_FILE", null) == "/etc/n8n/credentials-overwrite/overwrite.json")
    error_message = "A custom key must be reflected in both the mounted path and CREDENTIALS_OVERWRITE_DATA_FILE."
  }
}

run "credentials_overwrite_rejects_a_bad_secret_name" {
  command = plan

  variables {
    n8n_credentials_overwrite_secret_ref = {
      name = "Not_A_Valid_Name"
    }
  }

  expect_failures = [var.n8n_credentials_overwrite_secret_ref]
}

run "credentials_overwrite_rejects_an_overlong_secret_name_label" {
  command = plan

  variables {
    n8n_credentials_overwrite_secret_ref = {
      name = join("", [for i in range(64) : "a"])
    }
  }

  expect_failures = [var.n8n_credentials_overwrite_secret_ref]
}

run "credentials_overwrite_accepts_a_63_character_secret_name_label" {
  command = plan

  variables {
    n8n_credentials_overwrite_secret_ref = {
      name = join("", [for i in range(63) : "a"])
    }
  }

  assert {
    condition     = length(var.n8n_credentials_overwrite_secret_ref.name) == 63
    error_message = "A secret name label of exactly 63 characters must be accepted."
  }
}

run "credentials_overwrite_rejects_a_bad_key" {
  command = plan

  variables {
    n8n_credentials_overwrite_secret_ref = {
      name = "n8n-credentials-overwrite"
      key  = ".."
    }
  }

  expect_failures = [var.n8n_credentials_overwrite_secret_ref]
}

run "credentials_overwrite_conflicts_with_extra_env" {
  command = plan

  variables {
    n8n_credentials_overwrite_secret_ref = {
      name = "n8n-credentials-overwrite"
    }
    n8n_extra_env = [{ name = "CREDENTIALS_OVERWRITE_DATA_FILE", value = "/tmp/whatever" }]
  }

  expect_failures = [var.n8n_credentials_overwrite_secret_ref]
}

run "credentials_overwrite_reserves_the_volume_name" {
  command = plan

  variables {
    n8n_credentials_overwrite_secret_ref = {
      name = "n8n-credentials-overwrite"
    }
    n8n_extra_volumes = [{
      name   = "credentials-overwrite"
      secret = { secret_name = "something-else" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "credentials-overwrite"
      mount_path = "/opt/something-else"
    }]
  }

  expect_failures = [var.n8n_credentials_overwrite_secret_ref]
}

run "credentials_overwrite_reserves_the_mount_path" {
  command = plan

  variables {
    n8n_credentials_overwrite_secret_ref = {
      name = "n8n-credentials-overwrite"
    }
    n8n_extra_volumes = [{
      name   = "my-own-mount"
      secret = { secret_name = "something-else" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "my-own-mount"
      mount_path = "/etc/n8n/credentials-overwrite"
    }]
  }

  expect_failures = [var.n8n_credentials_overwrite_secret_ref]
}

# n8n_credentials_overwrite_secret_ref's own collision validation only
# checked n8n_extra_env (the plain escape hatch), not
# n8n_extra_env_from_secret (the Secret-backed one), even though both render
# into the same env.shared map: a caller using the Secret-backed input
# instead of the plain one hit no guard at all until the matching validation
# was added above.
run "credentials_overwrite_conflicts_with_extra_env_from_secret" {
  command = plan

  variables {
    n8n_credentials_overwrite_secret_ref = {
      name = "n8n-credentials-overwrite"
    }
    n8n_extra_env_from_secret = [
      { name = "CREDENTIALS_OVERWRITE_DATA_FILE", secret_name = "something-else", secret_key = "value" },
    ]
  }

  expect_failures = [var.n8n_credentials_overwrite_secret_ref]
}

# ── Pod DNS: n8n_dns_config ───────────────────────────────────────────────────

run "dns_config_omits_the_key_by_default" {
  command = plan

  assert {
    condition     = !contains(keys(local.k8s_values_dns), "dnsConfig")
    error_message = "With n8n_dns_config null, the dnsConfig key must be omitted from the values tree entirely."
  }
}

run "dns_config_renders_ndots" {
  command = plan

  variables {
    n8n_dns_config = {
      options = [{ name = "ndots", value = "1" }]
    }
  }

  assert {
    condition     = local.k8s_values_dns.dnsConfig.options[0].name == "ndots" && local.k8s_values_dns.dnsConfig.options[0].value == "1"
    error_message = "n8n_dns_config.options must reach the chart's dnsConfig.options."
  }
}

# A valueless option is valid in the pod spec (edns0, single-request-reopen).
# The ndots validation once chained || and &&, which Terraform 1.11 (the floor)
# evaluates eagerly, so `tonumber(null)` failed the plan. Ported from
# n8n-io/terraform-aws-n8n#179; run on the floor binary as well.
run "dns_config_accepts_a_valueless_option_beside_ndots" {
  command = plan

  variables {
    n8n_dns_config = {
      options = [{ name = "ndots", value = "1" }, { name = "edns0" }]
    }
  }

  assert {
    condition     = local.k8s_values_dns.dnsConfig.options[0].name == "ndots" && local.k8s_values_dns.dnsConfig.options[1].name == "edns0"
    error_message = "A valueless option beside ndots must be accepted and reach the chart's dnsConfig.options."
  }
}

run "dns_config_renders_nameservers_and_searches" {
  command = plan

  variables {
    n8n_dns_config = {
      nameservers = ["10.0.0.10"]
      searches    = ["svc.cluster.local"]
    }
  }

  assert {
    condition     = tolist(local.k8s_values_dns.dnsConfig.nameservers) == tolist(["10.0.0.10"])
    error_message = "n8n_dns_config.nameservers must reach the chart's dnsConfig.nameservers."
  }

  assert {
    condition     = tolist(local.k8s_values_dns.dnsConfig.searches) == tolist(["svc.cluster.local"])
    error_message = "n8n_dns_config.searches must reach the chart's dnsConfig.searches."
  }
}

run "dns_config_rejects_an_overlong_search_label" {
  command = plan

  variables {
    n8n_dns_config = {
      searches = ["${join("", [for i in range(64) : "a"])}.example"]
    }
  }

  expect_failures = [var.n8n_dns_config]
}

run "dns_config_accepts_a_63_character_search_label" {
  command = plan

  variables {
    n8n_dns_config = {
      searches = ["${join("", [for i in range(63) : "a"])}.example"]
    }
  }

  assert {
    condition     = length(split(".", local.k8s_values_dns.dnsConfig.searches[0])[0]) == 63
    error_message = "A search label of exactly 63 characters must be accepted and reach dnsConfig.searches."
  }
}

run "dns_config_rejects_more_than_three_nameservers" {
  command = plan

  variables {
    n8n_dns_config = {
      nameservers = ["10.0.0.10", "10.0.0.11", "10.0.0.12", "10.0.0.13"]
    }
  }

  expect_failures = [var.n8n_dns_config]
}

run "dns_config_rejects_a_malformed_nameserver" {
  command = plan

  variables {
    n8n_dns_config = {
      nameservers = ["not-an-ip"]
    }
  }

  expect_failures = [var.n8n_dns_config]
}

run "dns_config_rejects_an_out_of_range_ndots" {
  command = plan

  variables {
    n8n_dns_config = {
      options = [{ name = "ndots", value = "16" }]
    }
  }

  expect_failures = [var.n8n_dns_config]
}

run "dns_config_rejects_a_fractional_ndots" {
  command = plan

  variables {
    n8n_dns_config = {
      options = [{ name = "ndots", value = "1.5" }]
    }
  }

  expect_failures = [var.n8n_dns_config]
}

# ── The queue survives a crash, and an in-place upgrade does not deadlock ─────
# The chart's generated valkey.conf carries no persistence directives, so the
# server's built-in defaults apply: RDB snapshots only, appendonly no, up to
# an hour of accepted jobs lost silently on a crash. And in standalone mode
# the chart renders a Deployment whose default RollingUpdate strategy starts
# the new pod against a ReadWriteOnce PVC the old pod still holds, so the
# first in-place values change deadlocks on Multi-Attach. The Recreate fix
# carries no input and is unconditional (and changing only a Deployment's
# strategy.type never itself restarts anything, so adopting it alone is
# quiet); the persistence toggle and the rotation-roll checksum both default
# off, so all three are asserted separately with no override_resource needed
# at the defaults.
run "the_valkey_deployment_recreates_rather_than_rolling" {
  command = plan

  variables {
    redis_backend = "valkey"
  }

  assert {
    condition = alltrue([
      for r in helm_release.valkey :
      yamldecode(r.values[0]).deploymentStrategy == "Recreate"
    ])
    error_message = "The Valkey Deployment must use Recreate: RollingUpdate against the chart's ReadWriteOnce PVC deadlocks every in-place upgrade on Multi-Attach."
  }

  assert {
    condition = alltrue([
      for r in helm_release.valkey :
      !can(yamldecode(r.values[0]).extraConfig)
    ])
    error_message = "valkey_append_only_enabled defaults to false, so the default plan must render no extraConfig at all, which is the chart's own default, not an empty string that would still mount a config file."
  }

  assert {
    condition = alltrue([
      for r in helm_release.valkey :
      !can(yamldecode(r.values[0]).podAnnotations)
    ])
    error_message = "valkey_password_rotation_roll_enabled defaults to false, so the default plan must render no podAnnotations at all: introducing that key is itself a pod-template change, and a default caller who rotated nothing and asked for nothing should not eat the one-time Recreate outage that adding it causes."
  }
}

run "enabling_append_only_persists_the_queue_across_a_crash" {
  command = plan

  variables {
    redis_backend              = "valkey"
    valkey_append_only_enabled = true
  }

  assert {
    condition = alltrue([
      for r in helm_release.valkey :
      strcontains(yamldecode(r.values[0]).extraConfig, "appendonly yes")
    ])
    error_message = "valkey_append_only_enabled = true must render appendonly yes into extraConfig, or a queue crash silently loses every job accepted since the last RDB snapshot."
  }

  assert {
    condition = alltrue([
      for r in helm_release.valkey :
      strcontains(yamldecode(r.values[0]).extraConfig, "appendfsync everysec")
    ])
    error_message = "appendfsync everysec must accompany appendonly, bounding the loss window to about one second of writes."
  }

  assert {
    condition = alltrue([
      for r in helm_release.valkey :
      yamldecode(r.values[0]).deploymentStrategy == "Recreate"
    ])
    error_message = "Recreate is not tied to the persistence toggle: the Multi-Attach deadlock exists either way."
  }
}

# ── Rotating the generated Valkey password rolls both sides, opt-in ───────────
# The n8n pods resolve the password from a secretKeyRef once at start and
# Valkey loads its ACL file once at start, so without a checksum annotation on
# both releases a rotation restarts nothing and the first unrelated restart on
# either side lands on the other side's generation, breaking the queue.
# valkey_password_rotation_roll_enabled defaults to false: introducing the
# checksum key into podAnnotations for the first time is itself a
# pod-template change, and with deploymentStrategy = Recreate already in
# place that first change takes Valkey fully down and back up once, not an
# overlap. A default caller who rotated nothing and asked for nothing should
# not eat that outage as a side effect of a module upgrade, so the whole
# mechanism is opt-in and renders nothing until explicitly turned on.
run "the_valkey_password_checksum_is_absent_until_opted_in" {
  command = plan

  variables {
    redis_backend = "valkey"
  }

  assert {
    condition     = length(local.k8s_values_pod_annotations) == 0
    error_message = "With valkey_password_rotation_roll_enabled at its default (false), no podAnnotations should be rendered on the n8n release."
  }

  assert {
    condition = alltrue([
      for r in helm_release.valkey :
      !can(yamldecode(r.values[0]).podAnnotations)
    ])
    error_message = "With valkey_password_rotation_roll_enabled at its default (false), the Valkey release must render no podAnnotations key."
  }
}

# The external-redis path has no module-generated credential to hash, and the
# gate keeps its rendered values byte-identical regardless of the toggle.
run "the_external_redis_path_renders_no_pod_annotations_even_when_enabled" {
  command = plan

  variables {
    redis_backend                         = "external"
    redis_host                            = "redis.internal.example.com"
    valkey_password_rotation_roll_enabled = true
  }

  assert {
    condition     = !contains(keys(local.k8s_values_final), "podAnnotations")
    error_message = "No podAnnotations key may render on the external-redis path; the checksum exists only for the credential the module itself generates, regardless of the toggle."
  }
}

# ── The n8n release waits for Postgres, not just for the Cluster manifest ─────
# A plan-time test cannot observe a race. What it can hold is the shape of the
# barrier: that a readiness gate exists on the CNPG path, that it polls the
# Cluster's own rw Service with no carriage returns in the script, that it is
# sized rather than BestEffort, that it carries no TTL (a TTL deletes the Job
# object itself, which would recreate it on every later plan, forever), and
# that it is absent on the external backend where the database is the
# caller's and already running. The edge from the release to this Job is the
# part that removes the race, and it is proven at apply by the graph itself
# rather than here.
run "the_cnpg_backend_gets_a_postgres_readiness_barrier" {
  command = plan

  assert {
    condition     = length(kubernetes_job_v1.cnpg_ready) == 1
    error_message = "The CNPG backend must create a readiness Job: kubectl_manifest applies the Cluster without waiting for it, so without this the n8n release starts against a database that may not exist yet."
  }

  assert {
    condition = strcontains(
      kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].command[2],
      local.cnpg_service_host
    )
    error_message = "The readiness Job must poll the CNPG Cluster's rw Service, which is the host the release connects to when no pooler is in front of it."
  }

  assert {
    condition     = !strcontains(kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].command[2], "\r")
    error_message = "The readiness script must contain no carriage returns: /bin/sh in the container is dash, and it reads `then\\r` as a word rather than a keyword, so a CRLF checkout would die on the script's first `if`."
  }

  # Reuses the operand image on purpose. A second image would be another pull
  # to schedule, another tag to keep current, and another thing to mirror on an
  # air-gapped cluster, for a binary the operand already ships.
  assert {
    condition     = kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].image == "ghcr.io/cloudnative-pg/postgresql:${var.cnpg_postgres_image_tag}"
    error_message = "The readiness Job must run the same operand image as the Cluster, which is where pg_isready comes from."
  }

  assert {
    condition     = kubernetes_job_v1.cnpg_ready[0].spec[0].ttl_seconds_after_finished == null
    error_message = "The readiness Job must not set ttl_seconds_after_finished: the TTL controller deletes the Job object itself, not just its completed pod, so Terraform would recreate it on every plan run past the TTL window, forever."
  }

  assert {
    condition = alltrue([
      kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].resources[0].requests.cpu == "50m",
      kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].resources[0].requests.memory == "64Mi",
      kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].resources[0].limits.cpu == "200m",
      kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].resources[0].limits.memory == "128Mi",
    ])
    error_message = "The readiness Job's container must declare requests and limits, or it cannot schedule where a ResourceQuota requires them and a LimitRange default applies unseen."
  }
}

run "an_external_postgres_gets_no_readiness_barrier" {
  command = plan

  variables {
    postgres_backend = "external"
    db_host          = "postgres.example.com"
    db_password      = "not-a-real-password"
  }

  assert {
    condition     = length(kubernetes_job_v1.cnpg_ready) == 0
    error_message = "The readiness Job belongs to the CNPG Cluster this module creates. On the external backend there is no Cluster to wait for, and polling a database the module does not own would fail an apply over the caller's own infrastructure."
  }
}

# cnpg_ready_timeout governs the same barrier: the default must reproduce the
# hardcoded 300-attempt / 2s-sleep budget this module shipped before the input
# existed, so a deployment that leaves it unset behaves unchanged.
run "cnpg_ready_timeout_defaults_to_the_original_budget" {
  command = plan

  assert {
    condition     = strcontains(kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].command[2], "-ge 300")
    error_message = "cnpg_ready_timeout must default to 600s, reproducing the 300-attempt threshold (300 x 2s sleep) this module hardcoded before the input existed."
  }

  assert {
    condition     = strcontains(kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].command[2], "within 600s")
    error_message = "The failure message must name the actual configured budget."
  }
}

# Raising it moves both the attempt threshold and the failure message, so a
# caller with a healthy but slow bootstrap (large WAL replay, cold storage)
# gets more time independent of n8n_helm_timeout, which this Job completes
# before helm_release.n8n's own wait even starts.
run "cnpg_ready_timeout_is_configurable" {
  command = plan

  variables {
    cnpg_ready_timeout = 1800
  }

  assert {
    condition     = strcontains(kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].command[2], "-ge 900")
    error_message = "cnpg_ready_timeout = 1800 must raise the attempt threshold to 900 (1800s / 2s sleep), not stay pinned at the old hardcoded 300."
  }

  assert {
    condition     = strcontains(kubernetes_job_v1.cnpg_ready[0].spec[0].template[0].spec[0].container[0].command[2], "within 1800s")
    error_message = "The failure message must name the raised budget, not the old hardcoded 10 minutes."
  }
}

run "cnpg_ready_timeout_rejects_a_fraction" {
  command = plan

  variables {
    cnpg_ready_timeout = 600.5
  }

  expect_failures = [var.cnpg_ready_timeout]
}

run "cnpg_ready_timeout_rejects_below_60" {
  command = plan

  variables {
    cnpg_ready_timeout = 59
  }

  expect_failures = [var.cnpg_ready_timeout]
}

# ── The database, pooler and queue are sized only when asked ──────────────────
# All twelve sizing inputs default null, rendering no resources key at all:
# today's BestEffort scheduling, unchanged for a caller who sets nothing.
run "backend_resources_are_absent_at_defaults" {
  command = plan

  assert {
    condition     = !contains(keys(yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec), "resources")
    error_message = "The CNPG Cluster must render no resources key while every cnpg_*_request/_limit input is null, or an existing deployment's BestEffort scheduling changes on adoption."
  }

  assert {
    condition = alltrue([
      for r in helm_release.valkey :
      !can(yamldecode(r.values[0]).resources)
    ])
    error_message = "The Valkey release must render no resources key while every valkey_*_request/_limit input is null."
  }

  assert {
    condition     = local.n8n_backend_cpu_request_millis["postgres"] == 0 && local.n8n_backend_cpu_request_millis["pooler"] == 0 && local.n8n_backend_cpu_request_millis["valkey"] == 0
    error_message = "Every backend term in the capacity model must be 0 while its sizing inputs are unset, matching the rendered reality that nothing was requested."
  }
}

run "cnpg_cluster_resources_reach_the_spec_when_set" {
  command = plan

  variables {
    cnpg_cpu_request    = "500m"
    cnpg_cpu_limit      = "2000m"
    cnpg_memory_request = "1Gi"
    cnpg_memory_limit   = "2Gi"
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.resources.requests.cpu == "500m"
    error_message = "cnpg_cpu_request must reach the Cluster spec verbatim."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.resources.requests.memory == "1Gi"
    error_message = "cnpg_memory_request must reach the Cluster spec verbatim."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.resources.limits.cpu == "2000m" && yamldecode(kubectl_manifest.cnpg_cluster[0].yaml_body).spec.resources.limits.memory == "2Gi"
    error_message = "cnpg_cpu_limit and cnpg_memory_limit must reach the Cluster spec verbatim."
  }
}

run "cnpg_cpu_request_rejects_a_memory_quantity" {
  command = plan

  variables {
    cnpg_cpu_request = "128Mi"
  }

  expect_failures = [var.cnpg_cpu_request]
}

run "cnpg_cpu_request_rejects_whitespace" {
  command = plan

  variables {
    cnpg_cpu_request = " 500m"
  }

  expect_failures = [var.cnpg_cpu_request]
}

run "cnpg_cpu_limit_rejects_a_memory_quantity" {
  command = plan

  variables {
    cnpg_cpu_limit = "256Mi"
  }

  expect_failures = [var.cnpg_cpu_limit]
}

run "cnpg_cpu_limit_rejects_whitespace" {
  command = plan

  variables {
    cnpg_cpu_limit = " 2000m"
  }

  expect_failures = [var.cnpg_cpu_limit]
}

run "cnpg_memory_request_rejects_a_cpu_quantity" {
  command = plan

  variables {
    cnpg_memory_request = "500m"
  }

  expect_failures = [var.cnpg_memory_request]
}

run "cnpg_memory_request_rejects_whitespace" {
  command = plan

  variables {
    cnpg_memory_request = "1Gi "
  }

  expect_failures = [var.cnpg_memory_request]
}

run "cnpg_memory_limit_rejects_a_cpu_quantity" {
  command = plan

  variables {
    cnpg_memory_limit = "2000m"
  }

  expect_failures = [var.cnpg_memory_limit]
}

run "cnpg_memory_limit_rejects_whitespace" {
  command = plan

  variables {
    cnpg_memory_limit = "2Gi "
  }

  expect_failures = [var.cnpg_memory_limit]
}

run "cnpg_pooler_resources_reach_the_spec_when_set" {
  command = plan

  variables {
    cnpg_pooler_enabled        = true
    db_postgresdb_ssl_enabled  = false
    cnpg_pooler_cpu_request    = "100m"
    cnpg_pooler_cpu_limit      = "500m"
    cnpg_pooler_memory_request = "128Mi"
    cnpg_pooler_memory_limit   = "256Mi"
  }

  assert {
    condition = alltrue([
      for m in kubectl_manifest.cnpg_pooler :
      yamldecode(m.yaml_body).spec.template.spec.containers[0].resources.requests.cpu == "100m"
    ])
    error_message = "The Pooler's pgbouncer container must carry cnpg_pooler_cpu_request; every database connection runs through it when enabled."
  }

  assert {
    condition = alltrue([
      for m in kubectl_manifest.cnpg_pooler :
      yamldecode(m.yaml_body).spec.template.spec.containers[0].resources.limits.memory == "256Mi"
    ])
    error_message = "The Pooler's pgbouncer container must carry cnpg_pooler_memory_limit."
  }
}

run "cnpg_pooler_cpu_request_rejects_a_memory_quantity" {
  command = plan

  variables {
    cnpg_pooler_cpu_request = "128Mi"
  }

  expect_failures = [var.cnpg_pooler_cpu_request]
}

run "cnpg_pooler_cpu_request_rejects_whitespace" {
  command = plan

  variables {
    cnpg_pooler_cpu_request = " 100m"
  }

  expect_failures = [var.cnpg_pooler_cpu_request]
}

run "cnpg_pooler_cpu_limit_rejects_a_memory_quantity" {
  command = plan

  variables {
    cnpg_pooler_cpu_limit = "256Mi"
  }

  expect_failures = [var.cnpg_pooler_cpu_limit]
}

run "cnpg_pooler_cpu_limit_rejects_whitespace" {
  command = plan

  variables {
    cnpg_pooler_cpu_limit = " 500m"
  }

  expect_failures = [var.cnpg_pooler_cpu_limit]
}

run "cnpg_pooler_memory_request_rejects_a_cpu_quantity" {
  command = plan

  variables {
    cnpg_pooler_memory_request = "100m"
  }

  expect_failures = [var.cnpg_pooler_memory_request]
}

run "cnpg_pooler_memory_request_rejects_whitespace" {
  command = plan

  variables {
    cnpg_pooler_memory_request = "128Mi "
  }

  expect_failures = [var.cnpg_pooler_memory_request]
}

run "cnpg_pooler_memory_limit_rejects_a_cpu_quantity" {
  command = plan

  variables {
    cnpg_pooler_memory_limit = "500m"
  }

  expect_failures = [var.cnpg_pooler_memory_limit]
}

run "cnpg_pooler_memory_limit_rejects_whitespace" {
  command = plan

  variables {
    cnpg_pooler_memory_limit = "256Mi "
  }

  expect_failures = [var.cnpg_pooler_memory_limit]
}

run "valkey_resources_reach_the_chart_values_when_set" {
  command = plan

  variables {
    redis_backend         = "valkey"
    valkey_cpu_request    = "250m"
    valkey_cpu_limit      = "1000m"
    valkey_memory_request = "256Mi"
    valkey_memory_limit   = "1Gi"
  }

  assert {
    condition = alltrue([
      for r in helm_release.valkey :
      yamldecode(r.values[0]).resources.requests.cpu == "250m" && yamldecode(r.values[0]).resources.requests.memory == "256Mi"
    ])
    error_message = "valkey_cpu_request and valkey_memory_request must reach the chart values verbatim."
  }

  assert {
    condition = alltrue([
      for r in helm_release.valkey :
      yamldecode(r.values[0]).resources.limits.cpu == "1000m" && yamldecode(r.values[0]).resources.limits.memory == "1Gi"
    ])
    error_message = "valkey_cpu_limit and valkey_memory_limit must reach the chart values verbatim."
  }
}

run "valkey_cpu_request_rejects_a_memory_quantity" {
  command = plan

  variables {
    valkey_cpu_request = "256Mi"
  }

  expect_failures = [var.valkey_cpu_request]
}

run "valkey_cpu_request_rejects_whitespace" {
  command = plan

  variables {
    valkey_cpu_request = " 250m"
  }

  expect_failures = [var.valkey_cpu_request]
}

run "valkey_cpu_limit_rejects_a_memory_quantity" {
  command = plan

  variables {
    valkey_cpu_limit = "1Gi"
  }

  expect_failures = [var.valkey_cpu_limit]
}

run "valkey_cpu_limit_rejects_whitespace" {
  command = plan

  variables {
    valkey_cpu_limit = " 1000m"
  }

  expect_failures = [var.valkey_cpu_limit]
}

run "valkey_memory_request_rejects_a_cpu_quantity" {
  command = plan

  variables {
    valkey_memory_request = "250m"
  }

  expect_failures = [var.valkey_memory_request]
}

run "valkey_memory_request_rejects_whitespace" {
  command = plan

  variables {
    valkey_memory_request = "256Mi "
  }

  expect_failures = [var.valkey_memory_request]
}

run "valkey_memory_limit_rejects_a_cpu_quantity" {
  command = plan

  variables {
    valkey_memory_limit = "1000m"
  }

  expect_failures = [var.valkey_memory_limit]
}

run "valkey_memory_limit_rejects_whitespace" {
  command = plan

  variables {
    valkey_memory_limit = "1Gi "
  }

  expect_failures = [var.valkey_memory_limit]
}

# The guard mirrors cnpg_resource_request_not_above_limit (postgres_cnpg.tf):
# a request above its own limit is a shape the Kubernetes API rejects
# outright, so the warning here must actually fire rather than only
# type-check.
run "valkey_cpu_request_above_its_limit_is_warned_about" {
  command = plan

  variables {
    redis_backend      = "valkey"
    valkey_cpu_request = "1000m"
    valkey_cpu_limit   = "500m"
  }

  expect_failures = [check.valkey_resource_request_not_above_limit]
}

run "valkey_memory_request_above_its_limit_is_warned_about" {
  command = plan

  variables {
    redis_backend         = "valkey"
    valkey_memory_request = "1Gi"
    valkey_memory_limit   = "256Mi"
  }

  expect_failures = [check.valkey_resource_request_not_above_limit]
}

run "valkey_request_at_its_limit_draws_no_warning" {
  command = plan

  variables {
    redis_backend         = "valkey"
    valkey_cpu_request    = "250m"
    valkey_cpu_limit      = "250m"
    valkey_memory_request = "256Mi"
    valkey_memory_limit   = "256Mi"
  }
}

# The Kubernetes rejection this check warns about only happens to a Valkey
# pod this module actually renders. On the external redis backend,
# helm_release.valkey never renders (redis_valkey.tf's count is gated on
# local.valkey_enabled), so a mismatched pair here is inert and must not
# warn, the same shape as postgres_cnpg.tf's cnpg_enabled gate.
run "valkey_resource_mismatch_on_the_external_backend_draws_no_warning" {
  command = plan

  variables {
    redis_backend      = "external"
    redis_host         = "redis.external.example.com"
    valkey_cpu_request = "1000m"
    valkey_cpu_limit   = "500m"
  }
}

# Hand-computed against this module's own defaults so a silent term change
# fails loudly: main 1 × 1000m (the chart carries no runner sidecar on a
# queue-mode main from 1.12.0), workers 10 × (500m + 200m task runner),
# webhooks 8 × 300m = 10400m with nothing backend-sized. Postgres and
# Valkey are both enabled by default (postgres_backend = "cnpg", redis_backend
# = "valkey"), but their terms stay 0 until their sizing inputs are set.
run "the_capacity_model_counts_nothing_from_unset_backends" {
  command = plan

  assert {
    condition     = local.n8n_peak_cpu_request_millis == 10400
    error_message = "Peak demand at the defaults must be 10400m: main 1000m, workers 7000m, webhooks 2400m, and zero from every backend whose sizing inputs are unset."
  }
}

run "the_capacity_model_counts_backend_terms_only_when_set" {
  command = plan

  variables {
    cnpg_cpu_request   = "500m"
    valkey_cpu_request = "250m"
  }

  assert {
    condition     = local.n8n_peak_cpu_request_millis == 11150
    error_message = "Peak demand must be 11150m: the 10400m base plus postgres 1 × 500m plus valkey 1 × 250m, now that both are set."
  }
}

run "the_pooler_term_counts_only_while_the_pooler_is_enabled" {
  command = plan

  variables {
    cnpg_pooler_enabled       = true
    db_postgresdb_ssl_enabled = false
    cnpg_pooler_cpu_request   = "100m"
  }

  assert {
    condition     = local.n8n_peak_cpu_request_millis == 10600
    error_message = "Peak demand must be 10600m: the 10400m base plus the pooler's 2 (cnpg_pooler_instances) × 100m, with postgres and valkey both still unsized."
  }
}

# Chart 1.12.0 and later (read off every release from 1.12.0 to 1.21.0, and
# 2.0.0) render the runner sidecar on worker pods only in queue mode, which
# this module always sets, so the model counts it 10 times (workers) and not
# on main. The module now requires chart 2.x, so 2.0.0 is the covered case.
run "the_capacity_model_counts_the_runner_on_workers_only_on_chart_2" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
  }

  assert {
    condition     = local.n8n_chart_has_worker_only_runners && local.n8n_main_task_runner_cpu_millis == 0
    error_message = "The default chart (2.0.0) runs runners on workers only, so main must carry no runner term."
  }

  assert {
    condition     = local.n8n_peak_cpu_request_millis == 10400
    error_message = "With runners on, peak must stay 10400m: the 200m sidecar is counted on the 10 workers (7000m includes it) and not on main (1000m)."
  }
}
run "the_capacity_model_counts_main_runner_when_queue_mode_values_are_deleted" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
    n8n_extra_helm_values    = "queueMode: null"
  }

  assert {
    condition     = local.n8n_main_task_runner_cpu_millis == 200 && local.n8n_peak_cpu_request_millis == 10600
    error_message = "Deleting queueMode through the Helm overlay removes the module's enabled setting, so capacity must include the main runner."
  }
}


run "the_capacity_model_counts_no_runner_anywhere_when_runners_are_off" {
  command = plan

  variables {
    n8n_task_runners_enabled = false
  }

  assert {
    condition     = local.n8n_peak_cpu_request_millis == 8400
    error_message = "With runners off, peak must be 8400m: main 1000m, workers 10 × 500m, webhooks 8 × 300m."
  }
}

# A prerelease of a covered version has an unverified topology, so it keeps
# the conservative allowance: main counts a runner too. (Charts below 1.12.0
# render the runner on main unconditionally and keep the same allowance, but
# the module's chart 2.x validation rejects them, so no run can reach that arm.)
run "the_capacity_model_stays_conservative_for_a_chart_prerelease" {
  command = plan

  variables {
    n8n_chart_version        = "2.1.0-rc.1"
    n8n_task_runners_enabled = true
  }

  assert {
    condition     = !local.n8n_chart_has_worker_only_runners && local.n8n_main_task_runner_cpu_millis == 200
    error_message = "A prerelease chart must keep counting a runner on main (200m)."
  }

  assert {
    condition     = local.n8n_peak_cpu_request_millis == 10600
    error_message = "A prerelease chart peak must be 10600m: main 1 × (1000m + 200m), workers 10 × 700m, webhooks 8 × 300m."
  }
}

# A mismatched request/limit pair on the external backend reaches no Cluster
# or Pooler at all (both are documented "only used when postgres_backend =
# cnpg" / "cnpg_pooler_enabled"), so the check must stay silent there, unlike
# every other case above where cnpg is the active backend. A run with no
# expect_failures fails outright if the check still fired.
run "the_resource_limit_check_stays_quiet_on_the_external_backend" {
  command = plan

  variables {
    postgres_backend        = "external"
    db_host                 = "postgres.example.com"
    db_password             = "not-a-real-password"
    cnpg_cpu_request        = "2000m"
    cnpg_cpu_limit          = "500m"
    cnpg_pooler_cpu_request = "500m"
    cnpg_pooler_cpu_limit   = "100m"
  }

  assert {
    condition     = length(kubectl_manifest.cnpg_cluster) == 0
    error_message = "postgres_backend = \"external\" must plan no CNPG Cluster; the caller's server is the database."
  }
}

# A mismatched Pooler request/limit pair reaches no Pooler at all while
# cnpg_pooler_enabled stays at its default (false), even with the Cluster
# itself active (postgres_backend = "cnpg"). Gating this half of the check
# on cnpg_enabled alone, rather than cnpg_pooler_enabled, would warn about a
# Pooler pod that is never rendered.
run "the_pooler_resource_limit_check_stays_quiet_with_the_pooler_disabled" {
  command = plan

  variables {
    cnpg_pooler_cpu_request = "500m"
    cnpg_pooler_cpu_limit   = "100m"
  }

  assert {
    condition     = length(kubectl_manifest.cnpg_pooler) == 0
    error_message = "cnpg_pooler_enabled defaults to false, so no Pooler should be planned."
  }
}

# ── The namespace takes the caller's labels and annotations ───────────────────
# Pod Security Admission is switched on by labeling the namespace, an object
# the caller cannot otherwise reach on the path where the module creates it.
run "namespace_labels_and_annotations_reach_the_namespace" {
  command = plan

  variables {
    k8s_namespace_labels = {
      "pod-security.kubernetes.io/enforce" = "restricted"
    }
    k8s_namespace_annotations = {
      "owner" = "platform-team"
    }
  }

  assert {
    condition     = kubernetes_namespace_v1.n8n[0].metadata[0].labels["pod-security.kubernetes.io/enforce"] == "restricted"
    error_message = "Caller labels must reach the namespace; the PSA enforce label is the reason the input exists."
  }

  assert {
    condition     = kubernetes_namespace_v1.n8n[0].metadata[0].labels["app.kubernetes.io/managed-by"] == "terraform-kubernetes-n8n"
    error_message = "The module's managed-by label must survive the merge when the caller does not override it."
  }

  assert {
    condition     = kubernetes_namespace_v1.n8n[0].metadata[0].annotations["owner"] == "platform-team"
    error_message = "Caller annotations must reach the namespace."
  }
}

run "namespace_labels_and_annotations_are_empty_by_default" {
  command = plan

  assert {
    condition     = try(length(kubernetes_namespace_v1.n8n[0].metadata[0].annotations), 0) == 0
    error_message = "With k8s_namespace_annotations at its default ({}), the namespace must carry no annotations, matching today's rendered namespace exactly."
  }

  assert {
    condition     = lookup(kubernetes_namespace_v1.n8n[0].metadata[0].labels, "app.kubernetes.io/managed-by", null) == "terraform-kubernetes-n8n"
    error_message = "With k8s_namespace_labels at its default ({}), the namespace must still carry the module's own managed-by label."
  }

  assert {
    condition     = try(length(kubernetes_namespace_v1.n8n[0].metadata[0].labels), 0) == 1
    error_message = "With k8s_namespace_labels at its default ({}), the namespace must carry exactly one label, the module's own managed-by, matching today's rendered namespace exactly."
  }
}

# ── Official n8n names are carved out of the DB_/QUEUE_ guard ─────────────────
# The DB_ and QUEUE_ reservations exist to protect module-written connection
# settings, but they also caught official n8n names the module writes nowhere:
# the external-Postgres mutual-TLS material the chart's own values comment
# says to supply through an env map, and the client tuning families. Those
# exact names pass; everything else under the prefixes stays blocked.
run "a_carved_out_db_name_passes_the_env_escape_hatch" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "DB_POSTGRESDB_SSL_CERT", value = "-----BEGIN CERTIFICATE-----\nMIIBtest\n-----END CERTIFICATE-----" },
      { name = "DB_POSTGRESDB_STATEMENT_TIMEOUT", value = "30000" },
    ]
  }

  assert {
    condition = nonsensitive(alltrue([
      for wanted in ["DB_POSTGRESDB_SSL_CERT", "DB_POSTGRESDB_STATEMENT_TIMEOUT"] :
      contains(keys(local.n8n_env_shared), wanted)
    ]))
    error_message = "Carved-out DB_ names must pass validation and render; without them an external Postgres requiring mutual TLS cannot be wired at all."
  }
}

run "a_carved_out_name_passes_the_secret_backed_input_too" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [
      {
        name        = "DB_POSTGRESDB_SSL_KEY"
        secret_name = "db-client-tls"
        secret_key  = "tls.key"
      },
    ]
  }

  assert {
    condition     = nonsensitive(contains(keys(local.n8n_env_shared), "DB_POSTGRESDB_SSL_KEY"))
    error_message = "The carve-out must apply to the secret-backed input as well; key material is exactly what belongs in a Secret rather than in values."
  }
}

run "a_connection_coordinate_is_still_refused_despite_the_carveouts" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "DB_POSTGRESDB_HOST", value = "not-the-module-database" },
    ]
  }

  # The carve-out is exact names, not a prefix hole: module-written connection
  # coordinates stay blocked, or the escape hatch could silently repoint the
  # deployment at another database.
  expect_failures = [var.n8n_extra_env]
}

run "ssl_ca_stays_refused_because_it_already_has_a_typed_door" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "DB_POSTGRESDB_SSL_CA", value = "-----BEGIN CERTIFICATE-----\nMIIBtest\n-----END CERTIFICATE-----" },
    ]
  }

  # Deliberately not carved out, unlike DB_POSTGRESDB_SSL_CERT/_KEY just above:
  # db_postgresdb_ssl_ca_pem already renders this exact destination through
  # the chart's own database.ssl.ca value, so opening this name here would let
  # a caller set the same thing two ways.
  expect_failures = [var.n8n_extra_env]
}

run "a_queue_client_tls_carveout_reaches_the_secret_backed_input" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [
      {
        name        = "QUEUE_BULL_REDIS_TLS_SERVERNAME"
        secret_name = "redis-client-tls"
        secret_key  = "servername"
      },
    ]
  }

  assert {
    condition     = nonsensitive(contains(keys(local.n8n_env_shared), "QUEUE_BULL_REDIS_TLS_SERVERNAME"))
    error_message = "QUEUE_BULL_REDIS_TLS_SERVERNAME is a carved-out name with no chart value of its own; it must pass the secret-backed guard."
  }
}

# ── Two silent misconfigurations now warn at plan time ────────────────────────

run "a_database_with_no_backup_warns_until_acknowledged" {
  command = plan

  variables {
    cnpg_backup_acknowledged = null
  }

  expect_failures = [check.cnpg_has_no_backup_configured]
}

run "acknowledging_the_backup_trade_silences_the_warning" {
  command = plan

  # The fixture's acknowledged = true is exactly this case; asserted
  # explicitly so the silencing path is pinned rather than incidental.
  assert {
    condition     = var.cnpg_backup_acknowledged == true
    error_message = "The fixture must acknowledge the backup trade, or every run in this file would warn."
  }
}

run "configuring_a_backup_silences_the_warning_by_fixing_it" {
  command = plan

  variables {
    cnpg_backup_acknowledged = null
    cnpg_backup = {
      barmanObjectStore = {
        destinationPath = "s3://backups/n8n"
        endpointURL     = "https://minio.internal.example.com"
      }
    }
    # The default image type cannot serve the in-tree barman path; that
    # pairing has its own check, out of scope here.
    cnpg_postgres_image_tag = "16"
  }

  # No expect_failures: with a backup configured the check passes.
  assert {
    condition     = var.cnpg_backup != null
    error_message = "This run exists to prove the check stays quiet when a backup is configured."
  }
}

run "a_lan_ip_without_allocator_annotations_warns" {
  command = plan

  variables {
    metrics_lan_expose = {
      enabled = true
      ip      = "192.0.2.10"
    }
  }

  expect_failures = [check.lan_expose_ip_is_allocator_specific]
}

run "the_cnpg_half_of_the_lan_expose_warning_fires_too" {
  command = plan

  variables {
    cnpg_lan_expose = {
      enabled = true
      ip      = "192.0.2.11"
    }
  }

  expect_failures = [check.lan_expose_ip_is_allocator_specific]
}

run "an_allocator_annotation_silences_the_lan_expose_warning" {
  command = plan

  variables {
    metrics_lan_expose = {
      enabled = true
      ip      = "192.0.2.10"
      annotations = {
        "io.cilium/lb-ipam-ips" = "192.0.2.10"
      }
    }
  }

  # No expect_failures: an explicit allocator annotation is the caller saying
  # they have met their allocator, whichever one it is.
  assert {
    condition     = length(var.metrics_lan_expose.annotations) > 0
    error_message = "This run exists to prove the check stays quiet when annotations are set."
  }
}

# ── Webhook processor and worker PodDisruptionBudgets ─────────────────────────
# The chart renders a budget for main only, and only when main runs more than
# one replica, which this module never does. These two are module-owned. The
# selectors must match the labels the chart puts on the pods or the budget
# guards nothing, and mocks cannot catch a selector typo, so pin them (checked
# against helm template of chart 2.0.0 by hand; tests/scripts/check-n8n-chart.sh does not check these selectors).
run "webhook_and_worker_pdbs_default_to_max_unavailable_one" {
  command = plan

  assert {
    condition = (
      kubernetes_pod_disruption_budget_v1.n8n_webhook[0].spec[0].max_unavailable == "1" &&
      kubernetes_pod_disruption_budget_v1.n8n_webhook[0].spec[0].selector[0].match_labels["app.kubernetes.io/component"] == "webhook-processor" &&
      kubernetes_pod_disruption_budget_v1.n8n_webhook[0].spec[0].selector[0].match_labels["app.kubernetes.io/name"] == "n8n" &&
      kubernetes_pod_disruption_budget_v1.n8n_webhook[0].spec[0].selector[0].match_labels["app.kubernetes.io/instance"] == "n8n"
    )
    error_message = "The webhook processor budget must allow one unavailable pod and select component=webhook-processor"
  }

  assert {
    condition = (
      kubernetes_pod_disruption_budget_v1.n8n_worker[0].spec[0].max_unavailable == "1" &&
      kubernetes_pod_disruption_budget_v1.n8n_worker[0].spec[0].selector[0].match_labels["app.kubernetes.io/component"] == "worker" &&
      kubernetes_pod_disruption_budget_v1.n8n_worker[0].spec[0].selector[0].match_labels["app.kubernetes.io/name"] == "n8n" &&
      kubernetes_pod_disruption_budget_v1.n8n_worker[0].spec[0].selector[0].match_labels["app.kubernetes.io/instance"] == "n8n"
    )
    error_message = "The worker budget must allow one unavailable pod and select component=worker"
  }

  assert {
    condition     = kubernetes_pod_disruption_budget_v1.n8n_webhook[0].metadata[0].namespace == "n8n" && kubernetes_pod_disruption_budget_v1.n8n_worker[0].metadata[0].namespace == "n8n"
    error_message = "Both budgets must live in the same namespace as the pods they select."
  }
}

run "webhook_pdb_can_be_disabled_independently" {
  command = plan

  variables {
    n8n_webhook_pdb_enabled = false
  }

  assert {
    condition     = length(kubernetes_pod_disruption_budget_v1.n8n_webhook) == 0 && length(kubernetes_pod_disruption_budget_v1.n8n_worker) == 1
    error_message = "n8n_webhook_pdb_enabled = false must drop only the webhook processor budget"
  }
}

run "worker_pdb_can_be_disabled_independently" {
  command = plan

  variables {
    n8n_worker_pdb_enabled = false
  }

  assert {
    condition     = length(kubernetes_pod_disruption_budget_v1.n8n_worker) == 0 && length(kubernetes_pod_disruption_budget_v1.n8n_webhook) == 1
    error_message = "n8n_worker_pdb_enabled = false must drop only the worker budget"
  }
}

# ══ Chart 2.0 adoption: n8n-io/terraform-aws-n8n#206 ═════════════════════════════
# The module targets n8n chart 2.0 (n8n 3.x). The environment is three flat maps,
# env.shared, env.worker and env.taskRunner, in place of config.extraEnv and its
# eight siblings; the task runner token is a Secret the module owns; and a
# handful of chart 1.x values are gone. helm_release.n8n.values is unknown at
# plan time under the mock providers, so everything here asserts the locals that
# build it (AGENTS.md, "Known mock provider limitations");
# tests/scripts/check-n8n-chart.sh renders the same locals through the real chart.
#
# local.n8n_env_shared is marked sensitive whenever it is read, because it merges
# var.n8n_otel_exporter_otlp_headers, a sensitive input, through a conditional.
# A condition that reads it is therefore wrapped in nonsensitive(): the wrapped
# result is a bool, and the wrap keeps a failing assertion readable. The wrap is
# harmless on the maps that are not sensitive.
#
# Every validation below has an expect_failures run, and every behavior an
# assert; where a reservation or a gate depends on an input, both directions are
# run, so a gate that is always on, never on, or tied to the wrong input fails
# somewhere in this file.
run "the_chart_and_image_pins_are_the_chart_2_0_pair" {
  command = plan

  assert {
    condition     = var.n8n_chart_version == "2.0.0"
    error_message = "n8n_chart_version must default to 2.0.0, the first stable release of chart 2."
  }

  # 3.4.1 is chart 2.0.0's own appVersion. The module still names it, so a chart
  # bump cannot move the running n8n version with no plan and no operator in
  # the loop.
  assert {
    condition     = var.n8n_image_tag == "3.4.1"
    error_message = "n8n_image_tag must default to 3.4.1, the appVersion of chart 2.0.0."
  }

  assert {
    condition     = helm_release.n8n.version == "2.0.0"
    error_message = "The n8n release must install the pinned chart version."
  }

  assert {
    condition     = local.k8s_values_image.image.tag == "3.4.1"
    error_message = "image.tag must carry the pinned n8n version into the chart."
  }

  assert {
    condition     = join(".", local.n8n_chart_version_parts) == "2.0.0"
    error_message = "n8n_chart_version_parts must split the pinned version: the capacity model reads it."
  }
}

# ── n8n_chart_version ───────────────────────────────────────────────────────
# The module passes n8n's environment through chart 2.0's env.* maps, which a
# chart 1.x does not read: it would start n8n with no database, queue or key.
# So chart major 2 is the floor, and the 2.0.0 release candidates (both ship an
# n8n 2.x appVersion whose main process cannot start under 2.0.0's runner
# settings) are refused by name. Any later prerelease is not.

run "chart_version_rejects_a_1_x_release" {
  command = plan

  variables {
    n8n_chart_version = "1.21.0"
  }

  expect_failures = [var.n8n_chart_version]
}

run "chart_version_rejects_a_1_x_prerelease" {
  command = plan

  variables {
    n8n_chart_version = "1.21.0-rc.1"
  }

  expect_failures = [var.n8n_chart_version]
}

run "chart_version_rejects_the_first_2_0_0_release_candidate" {
  command = plan

  variables {
    n8n_chart_version = "2.0.0-rc.1"
  }

  expect_failures = [var.n8n_chart_version]
}

run "chart_version_rejects_the_second_2_0_0_release_candidate" {
  command = plan

  variables {
    n8n_chart_version = "2.0.0-rc.2"
  }

  expect_failures = [var.n8n_chart_version]
}

run "chart_version_rejects_a_range" {
  command = plan

  variables {
    n8n_chart_version = "~> 2.0.0"
  }

  expect_failures = [var.n8n_chart_version]
}

run "chart_version_rejects_a_leading_v" {
  command = plan

  variables {
    n8n_chart_version = "v2.0.0"
  }

  expect_failures = [var.n8n_chart_version]
}

run "chart_version_accepts_a_later_minor" {
  command = plan

  variables {
    n8n_chart_version = "2.1.0"
  }

  assert {
    condition     = helm_release.n8n.version == "2.1.0" && join(".", local.n8n_chart_version_parts) == "2.1.0"
    error_message = "A later chart 2.x minor must be accepted and installed as named."
  }
}

# The refusal is scoped to 2.0.0-rc.N: a later prerelease is a pin the caller
# chose deliberately.
run "chart_version_accepts_a_later_release_candidate" {
  command = plan

  variables {
    n8n_chart_version = "2.1.0-rc.1"
  }

  assert {
    condition     = helm_release.n8n.version == "2.1.0-rc.1" && join(".", local.n8n_chart_version_parts) == "2.1.0-rc.1"
    error_message = "Only the 2.0.0 release candidates are refused; 2.1.0-rc.1 must be accepted."
  }
}

# ── n8n 2.x on chart 2.x ────────────────────────────────────────────────────
# Chart 2.x configures task runners the way n8n 3.x expects: an n8n 2.x main
# starts a runner anyway and stops at startup with a missing runner token, so the
# release would never become ready. The precondition on helm_release.n8n moves
# that failure to plan time for any pin that reads as a version below 3.0.

run "image_tag_rejects_n8n_2_x_on_chart_2_x" {
  command = plan

  variables {
    n8n_image_tag = "2.49.6"
  }

  expect_failures = [helm_release.n8n]
}

# A custom build tag still carries the version it was built from.
run "image_tag_rejects_a_custom_n8n_2_x_build_tag" {
  command = plan

  variables {
    n8n_image_tag = "2.49.6-mypackages"
  }

  expect_failures = [helm_release.n8n]
}

run "image_tag_rejects_a_v_prefixed_n8n_2_x_tag" {
  command = plan

  variables {
    n8n_image_tag = "v2.49.6"
  }

  expect_failures = [helm_release.n8n]
}

run "image_tag_accepts_n8n_3_x_on_chart_2_x" {
  command = plan

  variables {
    n8n_image_tag = "3.5.0"
  }

  assert {
    condition     = local.n8n_image_version_core == ["3", "5"]
    error_message = "An n8n 3.x tag must read as its major and minor and pass the chart 2.x gate."
  }
}

run "image_tag_accepts_a_custom_n8n_3_x_build_tag" {
  command = plan

  variables {
    n8n_image_repository      = "ghcr.io/example/n8n-with-nodes"
    n8n_image_tag             = "3.4.1-mypackages"
    n8n_task_runner_image_tag = "3.4.1"
  }

  assert {
    condition     = local.n8n_image_version_core == ["3", "4"]
    error_message = "A custom 3.x build tag must read as 3.4 and pass the chart 2.x gate."
  }
}

# A tag with no full MAJOR.MINOR.PATCH is not proof of anything: "2.49.mypackages"
# must not count as 2.49.0, or a caller whose tag merely resembles a version is
# refused for a guess.
run "an_image_tag_without_a_numeric_patch_is_not_judged" {
  command = plan

  variables {
    n8n_image_tag = "2.49.mypackages"
  }

  assert {
    condition     = local.n8n_image_version_core == null
    error_message = "A tag with no numeric patch must not be read as a version."
  }
}

run "an_image_tag_with_no_version_is_not_judged" {
  command = plan

  variables {
    n8n_image_tag = "mybuild-42"
  }

  assert {
    condition     = local.n8n_image_version_core == null
    error_message = "A tag that carries no version cannot be judged against the chart 2.x gate."
  }
}

# A null tag hands the decision to the chart, whose appVersion is n8n 3.x.
run "a_null_image_tag_is_never_judged" {
  command = plan

  variables {
    n8n_image_tag = null
  }

  assert {
    condition     = local.n8n_image_version_core == null
    error_message = "With no tag the chart's own n8n 3.x appVersion applies, so there is nothing to judge."
  }
}

# A custom image's own tag may carry no version at all; the runner tag is where
# the module's docs tell callers to put the underlying n8n version, so it decides
# there, and only there.
run "a_custom_image_is_judged_by_its_runner_tag_when_its_own_tag_has_no_version" {
  command = plan

  variables {
    n8n_image_repository      = "ghcr.io/example/n8n-with-nodes"
    n8n_image_tag             = "mybuild-42"
    n8n_task_runners_enabled  = true
    n8n_task_runner_image_tag = "2.49.6"
  }

  expect_failures = [helm_release.n8n]
}

run "a_custom_image_on_an_n8n_3_x_runner_tag_passes" {
  command = plan

  variables {
    n8n_image_repository      = "ghcr.io/example/n8n-with-nodes"
    n8n_image_tag             = "mybuild-42"
    n8n_task_runners_enabled  = true
    n8n_task_runner_image_tag = "3.4.1"
  }

  assert {
    condition     = local.n8n_image_version_core == ["3", "4"]
    error_message = "The runner tag must supply the version for a custom image whose own tag has none."
  }
}

# The runner tag says nothing about a stock image: it only tags the sidecar.
run "the_runner_tag_is_not_read_without_a_custom_repository" {
  command = plan

  variables {
    n8n_image_tag             = "mybuild-42"
    n8n_task_runner_image_tag = "2.49.6"
  }

  assert {
    condition     = local.n8n_image_version_core == null
    error_message = "n8n_task_runner_image_tag must not decide the n8n version while n8n_image_repository is null."
  }
}

# With task runners off the runner tag is documented as ignored, so it must not
# fail a plan either.
run "the_runner_tag_is_not_read_with_task_runners_off" {
  command = plan

  variables {
    n8n_image_repository      = "ghcr.io/example/n8n-with-nodes"
    n8n_image_tag             = "mybuild-42"
    n8n_task_runners_enabled  = false
    n8n_task_runner_image_tag = "2.49.6"
  }

  # The tag is set against runners that are off, which the module already warns
  # about; the warning is not what this run is about, and a failed check fails
  # the run unless it is named.
  expect_failures = [check.task_runner_image_tag_requires_task_runners]

  assert {
    condition     = local.n8n_image_version_core == null
    error_message = "An ignored n8n_task_runner_image_tag must not decide the n8n version."
  }
}

# The gate is scoped to chart major 2: a later major sets its own n8n floor,
# which this module cannot know.
run "chart_major_3_is_exempt_from_the_n8n_3_floor" {
  command = plan

  variables {
    n8n_chart_version = "3.0.0"
    n8n_image_tag     = "2.49.6"
  }

  assert {
    condition     = local.n8n_image_version_core == ["2", "49"] && helm_release.n8n.version == "3.0.0"
    error_message = "Chart 3.x must plan with an n8n 2.x tag: the n8n 3.0 floor belongs to chart major 2 only."
  }
}

# ── n8n_worker_concurrency and n8n_execution_concurrency_limit ──────────────
# Both set each worker's concurrency, and n8n takes it from the limit
# (N8N_CONCURRENCY_PRODUCTION_LIMIT) and ignores the --concurrency flag
# whenever the limit is anything but -1. Chart 2.0 fails the Helm render when
# both reach one worker, so the module refuses the pair at plan: the
# cross-check lives on n8n_execution_concurrency_limit, because Terraform
# forbids two variables' validations from referencing each other.

run "worker_concurrency_defaults_to_null_and_omits_the_flag" {
  command = plan

  assert {
    condition     = var.n8n_worker_concurrency == null
    error_message = "n8n_worker_concurrency must default to null so n8n's own default (10) applies."
  }

  assert {
    condition     = !contains(keys(local.k8s_values_final.queueMode), "workerConcurrency")
    error_message = "A null n8n_worker_concurrency must omit queueMode.workerConcurrency, matching the chart's own empty default."
  }
}

run "worker_concurrency_reaches_the_chart_when_set" {
  command = plan

  variables {
    n8n_worker_concurrency = 20
  }

  assert {
    condition     = local.k8s_values_final.queueMode.workerConcurrency == 20
    error_message = "n8n_worker_concurrency must reach queueMode.workerConcurrency."
  }

  assert {
    condition     = !contains(keys(local.n8n_env_worker), "N8N_CONCURRENCY_PRODUCTION_LIMIT")
    error_message = "Setting only the worker flag must not put the production limit in env.worker: the two would both reach the worker."
  }
}

run "worker_concurrency_rejects_below_one" {
  command = plan

  variables {
    n8n_worker_concurrency = 0
  }

  expect_failures = [var.n8n_worker_concurrency]
}

run "worker_concurrency_set_with_an_execution_limit_is_rejected" {
  command = plan

  variables {
    n8n_worker_concurrency          = 20
    n8n_execution_concurrency_limit = 50
  }

  expect_failures = [var.n8n_execution_concurrency_limit]
}

# The limit alone is a supported way to set each worker's concurrency: chart
# 2.0.0 removed executions.concurrency.productionLimit, so it travels as an
# env.worker entry, and only to workers.
run "execution_concurrency_limit_reaches_env_worker_only" {
  command = plan

  variables {
    n8n_execution_concurrency_limit = 25
  }

  assert {
    condition     = local.n8n_env_worker["N8N_CONCURRENCY_PRODUCTION_LIMIT"] == "25"
    error_message = "n8n_execution_concurrency_limit must reach env.worker as N8N_CONCURRENCY_PRODUCTION_LIMIT."
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_CONCURRENCY_PRODUCTION_LIMIT"))
    error_message = "The limit belongs in env.worker only: env.shared would hand it to the main pod and the webhook processors as well."
  }

  assert {
    condition     = !contains(keys(local.n8n_env_task_runner), "N8N_CONCURRENCY_PRODUCTION_LIMIT")
    error_message = "The runner sidecar must not receive the production limit."
  }

  assert {
    condition     = !contains(keys(local.k8s_values_final.queueMode), "workerConcurrency")
    error_message = "With n8n_worker_concurrency null the flag stays omitted, so the limit is the only source on a worker."
  }

  assert {
    condition     = !contains(keys(local.k8s_values_final.executions), "concurrency")
    error_message = "executions.concurrency was removed in chart 2.0.0 and fails its schema; the limit must not be rendered there."
  }
}

# ── N8N_CONCURRENCY_PRODUCTION_LIMIT in the escape hatches ──────────────────
# Reserved in exactly two cases, each of which this block exercises from both
# sides so that a reservation that is always on, never on, or tied to only one
# of the two inputs fails here:
#   1. n8n_execution_concurrency_limit != -1, where the module writes the name
#      into env.worker itself and a caller's env.shared entry would be shadowed
#      on workers and differ on every other pod;
#   2. n8n_worker_concurrency set, where chart 2.0 fails the render whenever the
#      flag and a caller-supplied production limit both reach a worker (its
#      validation walks the user's env maps too, not only the typed value).
# At the defaults (-1 and null) nothing collides, so the name stays usable for a
# caller who wants a limit on the main pod and the webhook processors too.

run "the_production_limit_name_is_free_at_the_defaults" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "N8N_CONCURRENCY_PRODUCTION_LIMIT", value = "50" }]
  }

  assert {
    condition     = !contains(local.n8n_managed_env_names, "N8N_CONCURRENCY_PRODUCTION_LIMIT")
    error_message = "With the worker flag null and the limit at -1 nothing collides, so the name must not be reserved."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_CONCURRENCY_PRODUCTION_LIMIT", null) == "50")
    error_message = "A caller's own production limit must reach env.shared while nothing else sets the name."
  }
}

run "the_production_limit_name_is_reserved_while_the_worker_flag_is_set" {
  command = plan

  variables {
    n8n_worker_concurrency = 20
    n8n_extra_env          = [{ name = "N8N_CONCURRENCY_PRODUCTION_LIMIT", value = "50" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_production_limit_name_is_reserved_while_the_limit_is_set" {
  command = plan

  variables {
    n8n_execution_concurrency_limit = 50
    n8n_extra_env                   = [{ name = "N8N_CONCURRENCY_PRODUCTION_LIMIT", value = "20" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_production_limit_name_is_free_in_the_secret_backed_input_at_the_defaults" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [{ name = "N8N_CONCURRENCY_PRODUCTION_LIMIT", secret_name = "limits", secret_key = "production" }]
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_CONCURRENCY_PRODUCTION_LIMIT", null) == { secretKeyRef = { name = "limits", key = "production" } })
    error_message = "The secret-backed input must reach env.shared as a reference while the name is unreserved."
  }
}

run "the_production_limit_name_is_reserved_in_the_secret_backed_input_while_the_worker_flag_is_set" {
  command = plan

  variables {
    n8n_worker_concurrency    = 20
    n8n_extra_env_from_secret = [{ name = "N8N_CONCURRENCY_PRODUCTION_LIMIT", secret_name = "limits", secret_key = "production" }]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

run "the_production_limit_name_is_reserved_in_the_secret_backed_input_while_the_limit_is_set" {
  command = plan

  variables {
    n8n_execution_concurrency_limit = 50
    n8n_extra_env_from_secret       = [{ name = "N8N_CONCURRENCY_PRODUCTION_LIMIT", secret_name = "limits", secret_key = "production" }]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

# ── Secrets: the core Secret and the task runner token ──────────────────────
# Chart 2.0 reads exactly one key from secretRefs.existingSecret, the encryption
# key, and takes the task runner token from a Secret of its own. The core Secret
# still carries the three keys chart 1.x read (N8N_HOST, N8N_PORT,
# N8N_PROTOCOL), and only for a rollback to a chart 1.x release: a Helm
# rollback does not restore a Terraform-owned Secret, so without them any 1.x
# pod that starts afterwards sits in CreateContainerConfigError. Chart 2.0
# never reads them.

run "the_core_secret_carries_the_encryption_key_and_the_rollback_keys_only" {
  command = plan

  assert {
    condition     = nonsensitive(sort(keys(kubernetes_secret.n8n[0].data))) == tolist(["N8N_ENCRYPTION_KEY", "N8N_HOST", "N8N_PORT", "N8N_PROTOCOL"])
    error_message = "The core Secret must hold N8N_ENCRYPTION_KEY, the one key chart 2.0 reads, plus the three rollback keys, and nothing else: no database or Redis credential, no runner token."
  }

  assert {
    condition = nonsensitive(
      kubernetes_secret.n8n[0].data["N8N_HOST"] == "n8n.test.example.com" &&
      kubernetes_secret.n8n[0].data["N8N_PORT"] == "5678" &&
      kubernetes_secret.n8n[0].data["N8N_PROTOCOL"] == "http"
    )
    error_message = "The rollback keys must keep the values the module has always written, which a chart 1.x pod reads as required secretKeyRefs."
  }

  assert {
    condition     = local.k8s_values_secret_refs.secretRefs.existingSecret == kubernetes_secret.n8n[0].metadata[0].name
    error_message = "secretRefs.existingSecret must name the core Secret, which is where the chart reads N8N_ENCRYPTION_KEY."
  }
}

# The task runner token must never share the core Secret: with
# secretRefs.existingSecret set, which the module always does, the chart would
# read the token from whatever Secret that names, and that may be the caller's own.
run "the_task_runner_token_is_not_in_the_core_secret" {
  command = plan

  assert {
    condition     = !contains(nonsensitive(keys(kubernetes_secret.n8n[0].data)), "N8N_RUNNERS_AUTH_TOKEN")
    error_message = "The runner token must live in its own Secret, not in the one that may be replaced by the caller's."
  }
}

run "the_task_runner_token_secret_follows_task_runners" {
  command = plan

  assert {
    condition     = length(kubernetes_secret_v1.n8n_task_runner_token) == 1 && length(random_password.task_runner_token) == 1
    error_message = "With task runners on (the default) the module must generate the runner token and hold it in a Secret."
  }

  assert {
    condition     = kubernetes_secret_v1.n8n_task_runner_token[0].metadata[0].name == "n8n-task-runner-token"
    error_message = "The token Secret must be named n8n-task-runner-token, the name taskRunners.authToken points the chart at."
  }

  assert {
    condition     = nonsensitive(keys(kubernetes_secret_v1.n8n_task_runner_token[0].data)) == tolist(["N8N_RUNNERS_AUTH_TOKEN"])
    error_message = "The token Secret must carry exactly N8N_RUNNERS_AUTH_TOKEN, the key the chart reads."
  }

  assert {
    condition     = random_password.task_runner_token[0].length == 32 && random_password.task_runner_token[0].special == false
    error_message = "The token must be 32 characters without specials, so it is safe in any env or header context."
  }
}

run "the_task_runner_token_secret_is_absent_with_task_runners_off" {
  command = plan

  variables {
    n8n_task_runners_enabled = false
  }

  assert {
    condition     = length(kubernetes_secret_v1.n8n_task_runner_token) == 0 && length(random_password.task_runner_token) == 0
    error_message = "With task runners off the chart starts no sidecar and asks for no token, so the module must generate and store none."
  }

  assert {
    condition     = !contains(keys(local.k8s_values_task_runners.taskRunners), "authToken")
    error_message = "With task runners off the values must carry no authToken reference."
  }
}

# The token Secret does not depend on the core Secret: the module keeps it even
# when the caller supplies the core one, because chart 2.0 reads the token from
# the Secret taskRunners.authToken names, not from secretRefs.existingSecret.
run "the_task_runner_token_secret_survives_a_caller_managed_core_secret" {
  command = plan

  variables {
    n8n_encryption_key_secret_ref = { name = "caller-n8n-secrets" }
  }

  assert {
    condition     = length(kubernetes_secret.n8n) == 0
    error_message = "The module's core Secret must be absent when the caller supplies the encryption key Secret."
  }

  assert {
    condition     = length(kubernetes_secret_v1.n8n_task_runner_token) == 1 && length(random_password.task_runner_token) == 1
    error_message = "The runner token Secret must not follow the core Secret: the chart cannot read the token from a Secret the module neither creates nor edits."
  }

  assert {
    condition     = local.k8s_values_task_runners.taskRunners.authToken.existingSecret == "n8n-task-runner-token" && local.k8s_values_secret_refs.secretRefs.existingSecret == "caller-n8n-secrets"
    error_message = "The chart must read the encryption key from the caller's Secret and the runner token from the module's."
  }
}

run "the_chart_reads_the_runner_token_from_the_module_secret" {
  command = plan

  assert {
    condition = local.k8s_values_task_runners.taskRunners.authToken == {
      existingSecret    = "n8n-task-runner-token"
      existingSecretKey = "N8N_RUNNERS_AUTH_TOKEN"
    }
    error_message = "taskRunners.authToken must name the module's token Secret and its one key."
  }

  assert {
    condition = (
      local.k8s_values_task_runners.taskRunners.authToken.existingSecret == kubernetes_secret_v1.n8n_task_runner_token[0].metadata[0].name &&
      contains(nonsensitive(keys(kubernetes_secret_v1.n8n_task_runner_token[0].data)), local.k8s_values_task_runners.taskRunners.authToken.existingSecretKey)
    )
    error_message = "The Secret and key the chart is pointed at must be the ones the module creates, or every worker pod sits in CreateContainerConfigError."
  }

  # A literal would land in the Helm release values and in the release Secret
  # Helm keeps per revision. The reference form keeps the value out of both.
  assert {
    condition     = !contains(keys(local.k8s_values_task_runners.taskRunners.authToken), "value")
    error_message = "The token must reach the chart by reference only; taskRunners.authToken.value is gone in chart 2.0 and would put the secret in the release."
  }
}

# ── Task runners: the launcher config ───────────────────────────────────────
# n8n 3.0 reads whether Python runs from the launcher config, not from
# N8N_NATIVE_PYTHON_RUNNER or taskRunners.nativePythonRunner, both retired. The
# module mounts its own launcher config, so n8n_task_runner_python_enabled acts
# there: false leaves the Python runner out and the launcher never starts one.

run "the_launcher_config_lists_both_runners_by_default" {
  command = plan

  assert {
    condition = [
      for r in jsondecode(kubernetes_config_map_v1.task_runners_config[0].data["n8n-task-runners.json"])["task-runners"] : r["runner-type"]
    ] == ["javascript", "python"]
    error_message = "By default the launcher must start a JavaScript and a Python runner."
  }
}

run "python_disabled_leaves_the_python_runner_out_of_the_launcher_config" {
  command = plan

  variables {
    n8n_task_runner_python_enabled = false
  }

  assert {
    condition = [
      for r in jsondecode(kubernetes_config_map_v1.task_runners_config[0].data["n8n-task-runners.json"])["task-runners"] : r["runner-type"]
    ] == ["javascript"]
    error_message = "n8n_task_runner_python_enabled = false must remove the Python runner from the launcher config; JavaScript is unaffected."
  }
}

run "the_retired_python_switches_are_not_rendered" {
  command = plan

  assert {
    condition     = !contains(keys(local.k8s_values_task_runners.taskRunners), "nativePythonRunner") && !contains(keys(local.k8s_values_task_runners.taskRunners), "broker")
    error_message = "taskRunners.nativePythonRunner and taskRunners.broker.listenAddress are retired in chart 2.0 and fail its render."
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_NATIVE_PYTHON_RUNNER"))
    error_message = "N8N_NATIVE_PYTHON_RUNNER is read by nothing on n8n 3.0 and only brings back a deprecation warning."
  }
}

run "the_javascript_runner_gets_the_n8n_3_launcher_settings" {
  command = plan

  assert {
    condition = one([
      for r in jsondecode(kubernetes_config_map_v1.task_runners_config[0].data["n8n-task-runners.json"])["task-runners"] : r.args if r["runner-type"] == "javascript"
      ]) == [
      "--disallow-code-generation-from-strings",
      "--disable-proto=delete",
      "--no-experimental-webstorage",
      "/opt/runners/task-runner-javascript/dist/start.js",
    ]
    error_message = "The JavaScript runner needs --no-experimental-webstorage on the n8n 3.x runners image, ahead of the entry point."
  }

  # The shutdown names the image's own launcher config forwards: without them in
  # allowed-env the launcher drops the settings before the runner sees them.
  assert {
    condition = alltrue([
      for r in jsondecode(kubernetes_config_map_v1.task_runners_config[0].data["n8n-task-runners.json"])["task-runners"] :
      contains(r["allowed-env"], "N8N_RUNNERS_GRACEFUL_SHUTDOWN_TIMEOUT")
    ])
    error_message = "Both runners must be allowed N8N_RUNNERS_GRACEFUL_SHUTDOWN_TIMEOUT."
  }

  assert {
    condition = contains(one([
      for r in jsondecode(kubernetes_config_map_v1.task_runners_config[0].data["n8n-task-runners.json"])["task-runners"] : r["allowed-env"] if r["runner-type"] == "javascript"
    ]), "N8N_RUNNERS_SHUTDOWN_FORCE_KILL_MARGIN")
    error_message = "The JavaScript runner must be allowed N8N_RUNNERS_SHUTDOWN_FORCE_KILL_MARGIN."
  }

  assert {
    condition = alltrue([
      for r in jsondecode(kubernetes_config_map_v1.task_runners_config[0].data["n8n-task-runners.json"])["task-runners"] :
      contains(r["allowed-env"], "N8N_RUNNERS_TASK_TIMEOUT")
    ])
    error_message = "Both runners must be allowed N8N_RUNNERS_TASK_TIMEOUT, the name env.taskRunner sends when n8n_task_runner_timeout is set."
  }
}

run "the_chart_mounts_the_module_launcher_config" {
  command = plan

  assert {
    condition = local.k8s_values_task_runners.taskRunners.customConfig == {
      enabled       = true
      configMapName = kubernetes_config_map_v1.task_runners_config[0].metadata[0].name
      configMapKey  = "n8n-task-runners.json"
    }
    error_message = "taskRunners.customConfig must name the ConfigMap and key the module creates."
  }

  assert {
    condition     = contains(keys(kubernetes_config_map_v1.task_runners_config[0].data), local.k8s_values_task_runners.taskRunners.customConfig.configMapKey)
    error_message = "The ConfigMap must carry the key the chart mounts."
  }
}

run "no_launcher_config_exists_with_task_runners_off" {
  command = plan

  variables {
    n8n_task_runners_enabled       = false
    n8n_task_runner_python_enabled = false
  }

  assert {
    condition     = length(kubernetes_config_map_v1.task_runners_config) == 0 && !contains(keys(local.k8s_values_task_runners.taskRunners), "customConfig")
    error_message = "With task runners off there is no sidecar to configure: no launcher ConfigMap and no customConfig reference."
  }
}

# ── N8N_PROXY_HOPS: where the value travels ─────────────────────────────────
# Chart 2.0 sets N8N_PROXY_HOPS = 1 itself on main and the webhook processors
# whenever an Ingress or an HTTPRoute is enabled, and refuses an env map that
# names it (n8n.validateEnv). So the module's n8n_proxy_hops takes one of two
# routes, and every pod type carries the input's value on either:
#   - an Ingress or route is rendered: chartEnvOverrides.shared for main and
#     the webhook processors, plus env.worker for the workers, which the chart
#     gives no hop count;
#   - none is: env.shared, which reaches all three.
# "Rendered" is the overlay-aware local, not create_ingress: n8n_extra_helm_values
# is merged last and can turn either on behind the module's back, or the
# module's own Ingress off.

run "proxy_hops_ride_the_chart_overrides_when_the_module_renders_an_ingress" {
  command = plan

  variables {
    n8n_proxy_hops = 2
  }

  assert {
    condition     = local.n8n_chart_sets_proxy_hops
    error_message = "With create_ingress = true the chart computes N8N_PROXY_HOPS itself."
  }

  assert {
    condition     = local.k8s_values_final.chartEnvOverrides.shared.N8N_PROXY_HOPS == "2"
    error_message = "n8n_proxy_hops must reach main and the webhook processors through chartEnvOverrides.shared, the one door chart 2.0 offers for a name it computes."
  }

  assert {
    condition     = local.n8n_env_worker["N8N_PROXY_HOPS"] == "2"
    error_message = "Workers get no chart-computed hop count, so env.worker must carry the input for it to mean every pod type."
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_PROXY_HOPS"))
    error_message = "env.shared must not name N8N_PROXY_HOPS where the chart computes it: chart 2.0 fails the render on the duplicate."
  }
}

run "proxy_hops_ride_env_shared_without_an_ingress" {
  command = plan

  variables {
    create_ingress = false
    n8n_proxy_hops = 2
  }

  assert {
    condition     = !local.n8n_chart_sets_proxy_hops
    error_message = "With no Ingress or route the chart computes nothing."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_PROXY_HOPS", null) == "2")
    error_message = "n8n_proxy_hops must reach every pod through env.shared when the chart sets no hop count."
  }

  assert {
    condition     = !contains(keys(local.n8n_env_worker), "N8N_PROXY_HOPS") && !contains(keys(local.k8s_values_final), "chartEnvOverrides")
    error_message = "Neither env.worker nor chartEnvOverrides may repeat the value: env.shared already reaches the workers, and chartEnvOverrides names a chart-computed value there is none of."
  }
}

# The overlay turns an Ingress on although create_ingress is false: the chart
# computes the name after all.
run "an_overlay_that_enables_the_ingress_moves_proxy_hops_to_the_overrides" {
  command = plan

  variables {
    create_ingress        = false
    n8n_proxy_hops        = 2
    n8n_extra_helm_values = <<-YAML
      ingress:
        enabled: true
    YAML
  }

  assert {
    condition     = local.n8n_chart_sets_proxy_hops
    error_message = "An overlay that enables ingress makes the chart compute N8N_PROXY_HOPS, whatever create_ingress says."
  }

  assert {
    condition     = local.k8s_values_final.chartEnvOverrides.shared.N8N_PROXY_HOPS == "2" && local.n8n_env_worker["N8N_PROXY_HOPS"] == "2"
    error_message = "The value must travel through chartEnvOverrides and env.worker once the overlay enables the Ingress."
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_PROXY_HOPS"))
    error_message = "env.shared must not name N8N_PROXY_HOPS once the overlay enables the Ingress."
  }
}

# The overlay turns the module's own Ingress off: the chart computes nothing.
run "an_overlay_that_disables_the_ingress_moves_proxy_hops_back_to_env_shared" {
  command = plan

  variables {
    n8n_proxy_hops        = 3
    n8n_extra_helm_values = <<-YAML
      ingress:
        enabled: false
    YAML
  }

  assert {
    condition     = !local.n8n_chart_sets_proxy_hops
    error_message = "An overlay that disables ingress leaves the chart with nothing to compute the hop count from."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_PROXY_HOPS", null) == "3") && !contains(keys(local.n8n_env_worker), "N8N_PROXY_HOPS")
    error_message = "With the Ingress overlaid off, env.shared must carry the value for every pod type."
  }
}

# Deleting the key is a deletion in Helm, and the chart's own default is no
# Ingress, so it lands on the same side as an explicit false.
run "an_overlay_that_nulls_the_ingress_key_moves_proxy_hops_back_to_env_shared" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      ingress: null
    YAML
  }

  assert {
    condition     = !local.n8n_chart_sets_proxy_hops && nonsensitive(lookup(local.n8n_env_shared, "N8N_PROXY_HOPS", null) == "1")
    error_message = "ingress: null deletes the module's whole Ingress block, which the chart treats as disabled."
  }
}

# An HTTPRoute is the other thing the chart sets the hop count for.
run "an_overlay_that_enables_an_httproute_moves_proxy_hops_to_the_overrides" {
  command = plan

  variables {
    create_ingress        = false
    n8n_proxy_hops        = 2
    n8n_extra_helm_values = <<-YAML
      httpRoute:
        enabled: true
    YAML
  }

  assert {
    condition     = local.n8n_chart_sets_proxy_hops
    error_message = "httpRoute.enabled makes the chart compute N8N_PROXY_HOPS."
  }

  assert {
    condition     = local.k8s_values_final.chartEnvOverrides.shared.N8N_PROXY_HOPS == "2" && local.n8n_env_worker["N8N_PROXY_HOPS"] == "2"
    error_message = "The value must travel through chartEnvOverrides and env.worker once an HTTPRoute is enabled."
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_PROXY_HOPS"))
    error_message = "env.shared must not name N8N_PROXY_HOPS once an HTTPRoute is enabled."
  }
}

run "a_disabled_httproute_leaves_proxy_hops_in_env_shared" {
  command = plan

  variables {
    create_ingress        = false
    n8n_extra_helm_values = <<-YAML
      httpRoute:
        enabled: false
    YAML
  }

  assert {
    condition     = !local.n8n_chart_sets_proxy_hops && nonsensitive(lookup(local.n8n_env_shared, "N8N_PROXY_HOPS", null) == "1")
    error_message = "httpRoute.enabled = false must not move the hop count out of env.shared."
  }
}

# The name stays reserved on every route: the module writes it itself.
run "proxy_hops_stay_reserved_without_an_ingress" {
  command = plan

  variables {
    create_ingress = false
    n8n_extra_env  = [{ name = "N8N_PROXY_HOPS", value = "3" }]
  }

  expect_failures = [var.n8n_extra_env]
}

# ── The webhook Ingress block ───────────────────────────────────────────────
# Chart 2.0 renamed ingress.webhookProcessor to ingress.webhook, gave it no
# `enabled` and dropped ingress.sticky. A retired key is not ignored: the chart
# schema rejects it at install time.

run "the_ingress_values_carry_no_retired_keys" {
  command = plan

  assert {
    condition     = !contains(keys(local.k8s_values_ingress.ingress), "webhookProcessor") && !contains(keys(local.k8s_values_ingress.ingress), "sticky")
    error_message = "ingress.webhookProcessor and ingress.sticky were removed in chart 2.0."
  }

  assert {
    condition     = sort(keys(local.k8s_values_ingress.ingress.webhook)) == tolist(["annotations", "className", "tls"])
    error_message = "ingress.webhook must carry exactly className, annotations and tls."
  }

  assert {
    condition = (
      local.k8s_values_ingress.ingress.webhook.annotations == local.k8s_values_ingress.ingress.annotations &&
      local.k8s_values_ingress.ingress.webhook.className == local.k8s_values_ingress.ingress.className
    )
    error_message = "The chart's webhook Ingress does not inherit ingress.annotations or ingress.className when it has its own block, so both must repeat the main Ingress's."
  }
}

# ── Redis TLS ───────────────────────────────────────────────────────────────
# Chart 2.0 computes QUEUE_BULL_REDIS_TLS from redis.tls, and fails the render if
# an env map names it too.

run "redis_tls_is_unset_by_default" {
  command = plan

  assert {
    condition     = !contains(keys(local.k8s_values_redis.redis), "tls")
    error_message = "redis.tls must be omitted unless a caller-supplied endpoint is declared to speak TLS."
  }
}

run "redis_tls_stays_unset_for_the_in_cluster_valkey" {
  command = plan

  variables {
    redis_backend                    = "valkey"
    redis_transit_encryption_enabled = true
  }

  assert {
    condition     = !contains(keys(local.k8s_values_redis.redis), "tls")
    error_message = "redis_transit_encryption_enabled is an assertion about an external endpoint: the in-cluster Valkey Service does not speak TLS, so redis.tls must stay unset."
  }
}

run "redis_tls_stays_unset_for_a_plaintext_external_endpoint" {
  command = plan

  variables {
    redis_backend = "external"
    redis_host    = "redis.internal.example.com"
  }

  assert {
    condition     = !contains(keys(local.k8s_values_redis.redis), "tls")
    error_message = "An external endpoint not declared to speak TLS must render no redis.tls."
  }
}

# ── Network policy egress ───────────────────────────────────────────────────
# Chart 2.0 renders networkPolicy.egress as given and, left empty, allows all
# egress, where chart 1.x always wrote DNS, the database port, the Redis port and
# 443. The module sends those four rules itself, so enabling the policy keeps
# meaning what it has always meant, and sends them whether or not the policy is
# on so that flipping the input alone is enough.

run "the_network_policy_egress_is_the_four_port_allowlist" {
  command = plan

  assert {
    condition     = local.k8s_values_network_policy.networkPolicy.enabled == false
    error_message = "The policy stays off by default."
  }

  assert {
    condition     = length(local.k8s_values_network_policy.networkPolicy.egress) == 4
    error_message = "The egress list must carry the four rules whether or not the policy is on."
  }

  assert {
    condition = (
      length(local.k8s_values_network_policy.networkPolicy.egress[0].ports) == 2 &&
      local.k8s_values_network_policy.networkPolicy.egress[0].ports[0] == { protocol = "UDP", port = 53 } &&
      local.k8s_values_network_policy.networkPolicy.egress[0].ports[1] == { protocol = "TCP", port = 53 }
    )
    error_message = "The first rule must allow DNS over both UDP and TCP."
  }

  assert {
    condition     = [for r in slice(local.k8s_values_network_policy.networkPolicy.egress, 1, 4) : r.ports[0].port] == [5432, 6379, 443]
    error_message = "The other rules must allow the database port, the Redis port and 443, in that order."
  }

  # A rule with no `to` matches every destination: the policy is a port
  # allowlist, which is what the variable's description promises.
  assert {
    condition     = alltrue([for r in local.k8s_values_network_policy.networkPolicy.egress : !contains(keys(r), "to") && alltrue([for p in r.ports : p.protocol == "UDP" || p.protocol == "TCP"])])
    error_message = "Every egress rule must name ports only, with no destination selector."
  }
}

run "the_network_policy_egress_follows_the_external_endpoints" {
  command = plan

  variables {
    postgres_backend = "external"
    db_host          = "postgres.internal.example.com"
    db_port          = 6432
    db_user          = "n8n_app"
    db_name          = "n8n_prod"
    db_password      = "not-a-real-password"
    redis_backend    = "external"
    redis_host       = "redis.internal.example.com"
    redis_port       = 6380
  }

  assert {
    condition     = [for r in slice(local.k8s_values_network_policy.networkPolicy.egress, 1, 4) : r.ports[0].port] == [6432, 6380, 443]
    error_message = "The database and Redis rules must follow db_port and redis_port on the external paths."
  }
}

run "the_network_policy_egress_follows_overlay_moved_ports" {
  command = plan

  variables {
    n8n_extra_helm_values = <<-YAML
      database:
        port: 6543
      redis:
        port: 6381
    YAML
  }

  assert {
    condition     = [for r in slice(local.k8s_values_network_policy.networkPolicy.egress, 1, 4) : r.ports[0].port] == [6543, 6381, 443]
    error_message = "An overlay that moves database.port or redis.port moves the ports n8n connects to, so the allowlist must follow it or the policy blocks the release's own backing services."
  }
}

# ── Webhook and editor URLs are always set ──────────────────────────────────
# Chart 2.0 no longer reads N8N_HOST or N8N_PROTOCOL from the core Secret, and
# computes N8N_WEBHOOK_URL and N8N_EDITOR_BASE_URL from webhook.url and
# editor.url alone. With no Ingress host for it to fall back to, n8n would have
# nothing to build either from, so the module sets both on every topology.

run "webhook_and_editor_urls_are_set_when_the_caller_owns_routing" {
  command = plan

  variables {
    create_ingress = false
  }

  assert {
    condition     = local.k8s_values_final.webhook.url == "https://n8n.test.example.com" && local.k8s_values_final.editor.url == "https://n8n.test.example.com"
    error_message = "With create_ingress = false both URLs must still reach the chart, from n8n_domain over https."
  }
}

# The routed host moves both URLs when the module owns the Ingress: n8n is
# reachable there, not at n8n_domain.
run "a_routed_ingress_host_moves_both_urls" {
  command = plan

  variables {
    k8s_ingress_host = "routed.test.example.com"
    n8n_domain       = "canonical.test.example.com"
  }

  assert {
    condition     = local.k8s_values_webhook.webhook.url == "https://routed.test.example.com" && local.k8s_values_editor.editor.url == "https://routed.test.example.com"
    error_message = "With the module's Ingress on, k8s_ingress_host is where n8n is reachable, so both URLs follow it."
  }
}

# n8n_webhook_url moves only the webhook half, so the OAuth redirect URI stays on
# the editor host even with the module's own Ingress rendering.
run "a_webhook_url_override_leaves_the_editor_url_on_the_ingress_host" {
  command = plan

  variables {
    n8n_webhook_url = "https://hooks.test.example.com"
  }

  assert {
    condition     = local.k8s_values_webhook.webhook.url == "https://hooks.test.example.com" && local.k8s_values_editor.editor.url == "https://n8n.test.example.com"
    error_message = "n8n_webhook_url must move webhook.url alone: editor.url stays on the host serving the editor."
  }
}

# ── Filesystem binary data: the mode is a ConfigMap reference ───────────────
# Chart 2.0 refuses N8N_DEFAULT_BINARY_DATA_MODE = filesystem as a literal in any
# env map in queue mode, because it cannot tell that the pods share a disk. The
# module has already checked that (n8n_binary_data_mode demands a writable
# mount covering the path), so the value goes in as a configMapKeyRef into a
# ConfigMap that exists in this mode only; a reference holds no value the chart
# can read.

run "filesystem_binary_data_mode_is_a_configmap_reference_not_a_literal" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_binary_data_path = "/opt/n8n-shared"

    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]

    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
  }

  assert {
    condition = nonsensitive(lookup(local.n8n_env_shared, "N8N_DEFAULT_BINARY_DATA_MODE", null) == {
      configMapKeyRef = {
        name = "n8n-binary-data"
        key  = "N8N_DEFAULT_BINARY_DATA_MODE"
      }
    })
    error_message = "The mode must reach env.shared as a configMapKeyRef, the only form chart 2.0 accepts for filesystem in queue mode."
  }

  assert {
    condition     = nonsensitive(alltrue([for name, value in local.n8n_env_shared : value != "filesystem"]))
    error_message = "No env.shared value may be the literal \"filesystem\": chart 2.0 fails the render on it."
  }

  assert {
    condition     = length(kubernetes_config_map_v1.n8n_binary_data) == 1
    error_message = "Filesystem mode must create the ConfigMap the reference points at."
  }

  assert {
    condition = (
      kubernetes_config_map_v1.n8n_binary_data[0].metadata[0].name == "n8n-binary-data" &&
      length(kubernetes_config_map_v1.n8n_binary_data[0].data) == 1 &&
      kubernetes_config_map_v1.n8n_binary_data[0].data["N8N_DEFAULT_BINARY_DATA_MODE"] == "filesystem"
    )
    error_message = "The ConfigMap must be the one the reference names and must carry the referenced key with the value \"filesystem\"."
  }

  # Both names are env.shared's alone: env.worker would silently win over them.
  assert {
    condition     = !contains(keys(local.n8n_env_worker), "N8N_DEFAULT_BINARY_DATA_MODE") && !contains(keys(local.n8n_env_worker), "N8N_STORAGE_PATH") && !contains(keys(local.n8n_env_task_runner), "N8N_DEFAULT_BINARY_DATA_MODE")
    error_message = "The binary data settings must live in env.shared only."
  }
}

run "database_binary_data_mode_creates_no_configmap" {
  command = plan

  assert {
    condition     = length(kubernetes_config_map_v1.n8n_binary_data) == 0
    error_message = "Database mode (the default) renders no mode reference, so it must create no ConfigMap for one."
  }
}

# ── OTLP headers from a Secret ──────────────────────────────────────────────
# The headers usually carry a credential, which the literal input persists in
# state, the Helm release and (chart 2.0 renders literal env.shared values into
# a ConfigMap) a ConfigMap anyone in the namespace can read. The Secret
# reference keeps it out of all three: chart 2.0 puts a reference in the
# container's explicit env list, never in the ConfigMap.

run "otlp_headers_render_nothing_by_default" {
  command = plan

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_OTEL_EXPORTER_OTLP_HEADERS"))
    error_message = "With both header inputs null and tracing off, no header variable may render."
  }
}

run "otlp_headers_secret_ref_renders_a_secret_key_ref" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers" }
  }

  assert {
    condition = nonsensitive(lookup(local.n8n_env_shared, "N8N_OTEL_EXPORTER_OTLP_HEADERS", null) == {
      secretKeyRef = {
        name = "n8n-otel-headers"
        key  = "headers"
      }
    })
    error_message = "The headers must reach env.shared as a secretKeyRef whose key defaults to \"headers\"."
  }
}

run "otlp_headers_secret_ref_honours_a_custom_key" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers", key = "authorization" }
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_OTEL_EXPORTER_OTLP_HEADERS", null) == { secretKeyRef = { name = "n8n-otel-headers", key = "authorization" } })
    error_message = "A custom key must reach the reference."
  }
}

run "otlp_headers_literal_still_renders_a_string" {
  command = plan

  variables {
    n8n_otel_enabled               = true
    n8n_otel_exporter_otlp_headers = "authorization=Bearer not-a-real-token"
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_OTEL_EXPORTER_OTLP_HEADERS", null) == "authorization=Bearer not-a-real-token")
    error_message = "The literal input must keep rendering the header string unchanged."
  }
}

run "otlp_headers_are_ignored_while_tracing_is_off" {
  command = plan

  variables {
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers" }
  }

  # The tuning check fires: staging a header reference before flipping the
  # master switch is legitimate, so it warns rather than fails.
  expect_failures = [check.otel_tuning_requires_master_switch]

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_OTEL_EXPORTER_OTLP_HEADERS"))
    error_message = "With n8n_otel_enabled = false no OTLP variable may render, the header reference included."
  }
}

run "otlp_headers_literal_and_secret_ref_are_mutually_exclusive" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers            = "authorization=Bearer not-a-real-token"
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers" }
  }

  expect_failures = [var.n8n_otel_exporter_otlp_headers_secret_ref]
}

run "otlp_headers_secret_ref_rejects_an_invalid_secret_name" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "Not_A_Valid_Name" }
  }

  expect_failures = [var.n8n_otel_exporter_otlp_headers_secret_ref]
}

run "otlp_headers_secret_ref_rejects_a_secret_name_over_253_characters" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = join(".", [for i in range(5) : join("", [for j in range(60) : "a"])]) }
  }

  expect_failures = [var.n8n_otel_exporter_otlp_headers_secret_ref]
}

run "otlp_headers_secret_ref_rejects_an_overlong_secret_name_label" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = join("", [for i in range(64) : "a"]) }
  }

  expect_failures = [var.n8n_otel_exporter_otlp_headers_secret_ref]
}

run "otlp_headers_secret_ref_accepts_a_63_character_secret_name_label" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = join("", [for i in range(63) : "a"]) }
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_OTEL_EXPORTER_OTLP_HEADERS", null) == { secretKeyRef = { name = var.n8n_otel_exporter_otlp_headers_secret_ref.name, key = "headers" } })
    error_message = "A 63-character per-label Secret-name limit imposed by the module must be accepted and rendered."
  }
}

run "otlp_headers_secret_ref_accepts_a_dotted_secret_name" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "team-a.otel-headers" }
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_OTEL_EXPORTER_OTLP_HEADERS", null) == { secretKeyRef = { name = "team-a.otel-headers", key = "headers" } })
    error_message = "A multi-label DNS-1123 subdomain is a valid Secret name."
  }
}

# Kubernetes rejects these as ConfigMap/Secret data keys even though they match
# the character set.
run "otlp_headers_secret_ref_rejects_a_dot_dot_key" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers", key = ".." }
  }

  expect_failures = [var.n8n_otel_exporter_otlp_headers_secret_ref]
}

run "otlp_headers_secret_ref_rejects_a_single_dot_key" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers", key = "." }
  }

  expect_failures = [var.n8n_otel_exporter_otlp_headers_secret_ref]
}

run "otlp_headers_secret_ref_rejects_a_key_starting_with_two_dots" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers", key = "..headers" }
  }

  expect_failures = [var.n8n_otel_exporter_otlp_headers_secret_ref]
}

run "otlp_headers_secret_ref_accepts_a_dotted_key" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers", key = "otlp.headers" }
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_OTEL_EXPORTER_OTLP_HEADERS", null) == { secretKeyRef = { name = "n8n-otel-headers", key = "otlp.headers" } })
    error_message = "A dotted key is a valid Secret key."
  }
}

run "otlp_headers_secret_ref_rejects_an_invalid_key" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers", key = "has space" }
  }

  expect_failures = [var.n8n_otel_exporter_otlp_headers_secret_ref]
}

run "otlp_headers_secret_ref_rejects_a_key_over_253_characters" {
  command = plan

  variables {
    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers", key = join("", [for i in range(254) : "k"]) }
  }

  expect_failures = [var.n8n_otel_exporter_otlp_headers_secret_ref]
}

# Reserved on both inputs, with the rest of the OTLP family.
run "the_otlp_headers_name_cannot_ride_the_env_escape_hatch" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "N8N_OTEL_EXPORTER_OTLP_HEADERS", value = "authorization=Bearer x" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_otlp_headers_name_cannot_ride_the_secret_backed_escape_hatch" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [{ name = "N8N_OTEL_EXPORTER_OTLP_HEADERS", secret_name = "s", secret_key = "k" }]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

# ── Reserved names after the move to env maps ───────────────────────────────
# N8N_HOST and N8N_PROTOCOL are free: neither the module nor chart 2.0 puts
# either on a pod any more (the core Secret still holds both, for a rollback
# only), so a caller who needs them has nothing to collide with. The names chart
# 2.0 computes from the module's executions.* and config values are reserved,
# because an env map naming one fails the Helm render, and merge() would
# otherwise let a caller's value silently replace one the module writes.

run "n8n_host_and_protocol_are_free_for_the_escape_hatch" {
  command = plan

  variables {
    n8n_extra_env = [
      { name = "N8N_HOST", value = "n8n.internal.example.com" },
      { name = "N8N_PROTOCOL", value = "https" },
    ]
  }

  assert {
    condition     = !contains(local.n8n_managed_env_names, "N8N_HOST") && !contains(local.n8n_managed_env_names, "N8N_PROTOCOL")
    error_message = "N8N_HOST and N8N_PROTOCOL must not be reserved: chart 2.0 never sets them on a pod."
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_HOST", null) == "n8n.internal.example.com" && lookup(local.n8n_env_shared, "N8N_PROTOCOL", null) == "https")
    error_message = "Both names must reach env.shared when a caller sets them."
  }
}

run "n8n_host_is_free_in_the_secret_backed_input_too" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [{ name = "N8N_HOST", secret_name = "hosts", secret_key = "n8n" }]
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_HOST", null) == { secretKeyRef = { name = "hosts", key = "n8n" } })
    error_message = "N8N_HOST must be settable from a Secret as well."
  }
}

# Each exact name the move added to the reserved list, asserted as membership
# so that dropping any one fails here, and end to end below for the names a
# caller is most likely to try.
run "the_names_chart_2_0_computes_are_reserved" {
  command = plan

  assert {
    condition = alltrue([
      for name in [
        "EXECUTIONS_TIMEOUT",
        "EXECUTIONS_TIMEOUT_MAX",
        "EXECUTIONS_DATA_PRUNE",
        "EXECUTIONS_DATA_MAX_AGE",
        "EXECUTIONS_DATA_PRUNE_MAX_COUNT",
        "EXECUTIONS_DATA_HARD_DELETE_BUFFER",
        "EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL",
        "EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL",
        "N8N_DEPLOYMENT_ARTIFACT",
        "N8N_GRACEFUL_SHUTDOWN_TIMEOUT",
        "N8N_WEBHOOK_URL",
        "N8N_EDITOR_BASE_URL",
        "N8N_PORT",
        "N8N_PROXY_HOPS",
        "EXECUTIONS_MODE",
        "N8N_DISABLE_PRODUCTION_MAIN_PROCESS",
        "TZ",
      ] : contains(local.n8n_managed_env_names, name)
    ])
    error_message = "Every name chart 2.0 computes from the module's values must be in n8n_managed_env_names."
  }

  # Retired with n8n 3.0 and chart 2.0.0: nothing sets them, and either only
  # brings back the deprecation warning n8n logs while it is set. They are
  # rejected as deprecated names ("remove it"), not reserved ("use the typed
  # input"): no module input or chart value owns either.
  assert {
    condition = alltrue([
      for name in ["OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS", "N8N_NATIVE_PYTHON_RUNNER"] :
      contains(local.n8n_deprecated_env_names, name) && !contains(local.n8n_managed_env_names, name)
    ])
    error_message = "The two retired names must be rejected as deprecated names, not reserved, so they cannot bring the deprecation warning back."
  }
}

run "executions_timeout_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "EXECUTIONS_TIMEOUT", value = "3600" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "executions_timeout_max_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "EXECUTIONS_TIMEOUT_MAX", value = "7200" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "executions_data_prune_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "EXECUTIONS_DATA_PRUNE", value = "false" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "executions_data_max_age_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "EXECUTIONS_DATA_MAX_AGE", value = "72" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "executions_data_prune_max_count_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "EXECUTIONS_DATA_PRUNE_MAX_COUNT", value = "100" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_deployment_artifact_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "N8N_DEPLOYMENT_ARTIFACT", value = "custom" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_graceful_shutdown_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "N8N_GRACEFUL_SHUTDOWN_TIMEOUT", value = "30" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_graceful_shutdown_name_is_rejected_from_the_secret_backed_input" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [{ name = "N8N_GRACEFUL_SHUTDOWN_TIMEOUT", secret_name = "s", secret_key = "k" }]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

run "the_retired_offload_name_is_still_rejected" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS", value = "true" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_retired_native_python_name_is_still_rejected" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "N8N_NATIVE_PYTHON_RUNNER", value = "true" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_retired_names_are_rejected_in_the_secret_backed_input_too" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [
      { name = "OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS", secret_name = "s", secret_key = "k" },
    ]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

run "the_retired_native_python_name_is_rejected_in_the_secret_backed_input_too" {
  command = plan

  variables {
    n8n_extra_env_from_secret = [
      { name = "N8N_NATIVE_PYTHON_RUNNER", secret_name = "s", secret_key = "k" },
    ]
  }

  expect_failures = [var.n8n_extra_env_from_secret]
}

run "the_webhook_and_editor_url_names_are_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "N8N_EDITOR_BASE_URL", value = "https://editor.example.com" }]
  }

  expect_failures = [var.n8n_extra_env]
}

run "the_port_name_is_rejected_from_extra_env" {
  command = plan

  variables {
    n8n_extra_env = [{ name = "N8N_PORT", value = "8080" }]
  }

  expect_failures = [var.n8n_extra_env]
}

# Every name the module can write into an env map is reserved, with every
# optional input that writes one switched on at once. The run is not allowed to
# be vacuous: the second assertion names a name per input and requires each.
run "every_name_the_module_can_render_into_an_env_map_is_reserved" {
  command = plan

  variables {
    n8n_timezone                                = "Europe/London"
    n8n_payload_size_max                        = 30
    n8n_log_level                               = "debug"
    n8n_metrics_enabled                         = true
    n8n_diagnostics_enabled                     = false
    n8n_unverified_packages_enabled             = true
    n8n_compression_max_decompressed_size_bytes = 1073741824
    n8n_compression_max_zip_entries             = 250
    n8n_community_packages_registry             = "https://registry.npmjs.org"
    n8n_node_max_old_space_size_mb              = 3072
    n8n_reinstall_missing_packages              = true
    n8n_webhook_cpu_request                     = "800m"
    n8n_webhook_cpu_limit                       = "1500m"
    n8n_webhook_memory_request                  = "1Gi"
    n8n_webhook_memory_limit                    = "2Gi"
    n8n_task_runner_timeout                     = 300
    n8n_execution_concurrency_limit             = 25
    db_postgresdb_ssl_enabled                   = true
    db_postgresdb_connection_timeout_ms         = 30000
    db_ping_timeout_ms                          = 8000
    db_ping_interval_seconds                    = 5
    redis_key_prefix                            = "tenant-a"

    n8n_image_repository       = "ghcr.io/example/n8n-with-nodes"
    n8n_image_tag              = "3.4.1-custom"
    n8n_task_runner_image_tag  = "3.4.1"
    n8n_custom_extensions_path = "/opt/n8n-nodes"

    n8n_credentials_overwrite_secret_ref = { name = "n8n-credentials-overwrite" }

    n8n_extra_ca_pem = <<-PEM
      -----BEGIN CERTIFICATE-----
      MIIBtest1234567890aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      -----END CERTIFICATE-----
    PEM

    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_endpoint           = "http://otel-collector:4318"
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers" }
    n8n_otel_exporter_service_name            = "n8n"
    n8n_otel_traces_sample_rate               = 0.25
    n8n_otel_traces_include_node_spans        = false
    n8n_otel_traces_inject_outbound           = true
    n8n_otel_traces_production_only           = true

    n8n_smtp = {
      host   = "mail.test.example.com"
      sender = "n8n@test.example.com"
      user   = "n8n@test.example.com"
      password_secret_ref = {
        name = "smtp-credentials"
      }
    }

    n8n_binary_data_mode = "filesystem"
    n8n_binary_data_path = "/opt/n8n-shared"

    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]

    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
  }

  # Two names are guarded by a validation on their own input instead of by the
  # list, because they are reserved only while that input is set: the existing
  # runs that expect failures on var.n8n_extra_ca_pem (NODE_EXTRA_CA_CERTS) and
  # var.n8n_credentials_overwrite_secret_ref (CREDENTIALS_OVERWRITE_DATA_FILE)
  # cover those.
  assert {
    condition = nonsensitive(alltrue([
      for name in concat(keys(local.n8n_env_shared), keys(local.n8n_env_worker), keys(local.n8n_env_task_runner)) :
      contains(local.n8n_managed_env_names, name) ||
      contains(["NODE_EXTRA_CA_CERTS", "CREDENTIALS_OVERWRITE_DATA_FILE"], name) ||
      anytrue([for p in local.n8n_managed_env_prefixes : startswith(name, p)])
    ]))
    error_message = "A name the module writes into env.shared, env.worker or env.taskRunner is neither reserved nor under a managed prefix, so n8n_extra_env could set it a second time."
  }

  assert {
    condition = nonsensitive(length(setsubtract(toset([
      "GENERIC_TIMEZONE", "N8N_PAYLOAD_SIZE_MAX", "N8N_LOG_LEVEL", "N8N_METRICS", "N8N_DIAGNOSTICS_ENABLED",
      "N8N_UNVERIFIED_PACKAGES_ENABLED", "N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES", "N8N_COMMUNITY_PACKAGES_REGISTRY",
      "NODE_OPTIONS", "N8N_REINSTALL_MISSING_PACKAGES", "N8N_RUNNERS_TASK_TIMEOUT", "DB_POSTGRESDB_SSL_ENABLED",
      "DB_PING_TIMEOUT_MS", "N8N_REDIS_KEY_PREFIX", "N8N_CUSTOM_EXTENSIONS", "CREDENTIALS_OVERWRITE_DATA_FILE",
      "NODE_EXTRA_CA_CERTS", "N8N_OTEL_ENABLED", "N8N_OTEL_EXPORTER_OTLP_HEADERS", "N8N_SMTP_HOST", "N8N_SMTP_PASS",
      "N8N_DEFAULT_BINARY_DATA_MODE", "N8N_STORAGE_PATH",
    ]), toset(keys(local.n8n_env_shared)))) == 0)
    error_message = "The run must turn on at least one input per module-written family, or it proves nothing about the reserved list."
  }

  assert {
    condition     = nonsensitive(contains(keys(local.n8n_env_worker), "N8N_CONCURRENCY_PRODUCTION_LIMIT") && contains(keys(local.n8n_env_task_runner), "N8N_RUNNERS_TASK_TIMEOUT"))
    error_message = "env.worker and env.taskRunner must be exercised too."
  }
}

# ── The env maps are disjoint ───────────────────────────────────────────────
# env.worker silently wins over a same-named env.shared key, so the module keeps
# each name in exactly one of the maps.
run "the_shared_and_worker_env_maps_never_repeat_a_name" {
  command = plan

  variables {
    n8n_execution_concurrency_limit = 25
    n8n_task_runner_timeout         = 300
  }

  assert {
    condition     = nonsensitive(length(setintersection(toset(keys(local.n8n_env_shared)), toset(keys(local.n8n_env_worker)))) == 0)
    error_message = "A name in both env.shared and env.worker would be resolved by chart precedence rather than by the module's intent."
  }
}

# ── The webhook processor HPA on chart 2.0 ──────────────────────────────────
# The chart's own webhook HPA is skipped by chart 2.0 only where KEDA scales the
# webhook processors, which this module never asks for. So on the KEDA path the
# module creates its own HPA and has to switch the chart's off, or two controllers
# would own one Deployment. The chart's HPA template has no behavior block and
# its schema rejects the key.

run "the_chart_webhook_hpa_is_off_on_the_keda_path" {
  command = plan

  variables {
    k8s_keda_installed = true
  }

  assert {
    condition     = local.k8s_values_hpa.hpa.webhookProcessor.enabled == false
    error_message = "With KEDA attested the module's own webhook HPA is the autoscaler; the chart's must be off or two controllers fight over the replica count."
  }

  assert {
    condition     = length(kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor) == 1
    error_message = "The module's webhook HPA must exist on the KEDA path."
  }
}

run "the_chart_webhook_hpa_follows_the_input_off_the_keda_path" {
  command = plan

  variables {
    n8n_webhook_hpa_enabled = false
  }

  assert {
    condition     = local.k8s_values_hpa.hpa.webhookProcessor.enabled == false && length(kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor) == 0
    error_message = "n8n_webhook_hpa_enabled = false must leave no webhook autoscaler of the module's or the chart's."
  }
}

run "the_chart_webhook_hpa_values_carry_no_behavior_block" {
  command = plan

  variables {
    n8n_webhook_hpa_scale_up_stabilization_window_seconds = 300
  }

  assert {
    condition     = !contains(keys(local.k8s_values_hpa.hpa.webhookProcessor), "behavior")
    error_message = "hpa.webhookProcessor.behavior is rejected by chart 2.0's schema; the stabilization window reaches only the HPA the module creates on the KEDA path."
  }

  assert {
    condition     = sort(keys(local.k8s_values_hpa.hpa.webhookProcessor)) == tolist(["enabled", "maxReplicas", "minReplicas", "targetCPUUtilizationPercentage"])
    error_message = "hpa.webhookProcessor must carry exactly enabled and the three bounds the chart reads."
  }
}

# ── No retired chart 1.x key is rendered ────────────────────────────────────
# Chart 2.0 fails the install on every key its n8n.retiredKeys list names
# (templates/_helpers.tpl) that a values file still sets, and rejects any other
# unknown key through its schema, so a stale key is not ignored: it stops the
# release. The two runs below turn on every input that writes into the values
# tree, on the default backends and on the external ones, and require that none
# of the retired paths appears anywhere in it.

run "no_retired_chart_1_x_key_is_rendered_on_the_default_backends" {
  command = plan

  variables {
    n8n_timezone                                = "Europe/London"
    n8n_payload_size_max                        = 30
    n8n_log_level                               = "debug"
    n8n_metrics_enabled                         = true
    n8n_diagnostics_enabled                     = false
    n8n_unverified_packages_enabled             = true
    n8n_compression_max_decompressed_size_bytes = 1073741824
    n8n_compression_max_zip_entries             = 250
    n8n_community_packages_registry             = "https://registry.npmjs.org"
    n8n_node_max_old_space_size_mb              = 3072
    n8n_reinstall_missing_packages              = true
    n8n_webhook_cpu_request                     = "800m"
    n8n_webhook_cpu_limit                       = "1500m"
    n8n_webhook_memory_request                  = "1Gi"
    n8n_webhook_memory_limit                    = "2Gi"
    n8n_task_runner_timeout                     = 300
    n8n_execution_concurrency_limit             = 25
    db_postgresdb_ssl_enabled                   = true
    db_postgresdb_connection_timeout_ms         = 30000
    db_ping_timeout_ms                          = 8000
    db_ping_interval_seconds                    = 5
    redis_key_prefix                            = "tenant-a"

    n8n_image_repository       = "ghcr.io/example/n8n-with-nodes"
    n8n_image_tag              = "3.4.1-custom"
    n8n_task_runner_image_tag  = "3.4.1"
    n8n_custom_extensions_path = "/opt/n8n-nodes"

    n8n_credentials_overwrite_secret_ref = { name = "n8n-credentials-overwrite" }

    n8n_extra_ca_pem = <<-PEM
      -----BEGIN CERTIFICATE-----
      MIIBtest1234567890aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      -----END CERTIFICATE-----
    PEM

    n8n_otel_enabled                          = true
    n8n_otel_exporter_otlp_endpoint           = "http://otel-collector:4318"
    n8n_otel_exporter_otlp_headers_secret_ref = { name = "n8n-otel-headers" }
    n8n_otel_exporter_service_name            = "n8n"
    n8n_otel_traces_sample_rate               = 0.25
    n8n_otel_traces_include_node_spans        = false
    n8n_otel_traces_inject_outbound           = true
    n8n_otel_traces_production_only           = true

    n8n_smtp = {
      host   = "mail.test.example.com"
      sender = "n8n@test.example.com"
      user   = "n8n@test.example.com"
      password_secret_ref = {
        name = "smtp-credentials"
      }
    }

    n8n_binary_data_mode = "filesystem"
    n8n_binary_data_path = "/opt/n8n-shared"

    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]

    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
  }

  assert {
    condition = alltrue([
      !can(local.k8s_values_final.config.extraEnv),
      !can(local.k8s_values_final.config.extraEnvFrom),
      !can(local.k8s_values_final.database.ssl.key),
      !can(local.k8s_values_final.database.useExternal),
      !can(local.k8s_values_final.executions.concurrency),
      !can(local.k8s_values_final.executions.extraEnv),
      !can(local.k8s_values_final.ingress.sticky),
      !can(local.k8s_values_final.ingress.webhookProcessor),
      !can(local.k8s_values_final.queueMode.workerExtraEnv),
      !can(local.k8s_values_final.redis.extraEnv),
      !can(local.k8s_values_final.redis.useExternal),
      !can(local.k8s_values_final.redis.worker.maxStalledCount),
      !can(local.k8s_values_final.s3),
      !can(local.k8s_values_final.secretRefs.env),
      !can(local.k8s_values_final.securityContext),
      !can(local.k8s_values_final.serviceAccount.awsRoleArn),
      !can(local.k8s_values_final.taskRunners.authToken.value),
      !can(local.k8s_values_final.taskRunners.broker),
      !can(local.k8s_values_final.taskRunners.extraEnv),
      !can(local.k8s_values_final.taskRunners.nativePythonRunner),
      !can(local.k8s_values_final.webhook.extraEnv),
      !can(local.k8s_values_final.webhook.timeout),
      !can(local.k8s_values_final.webhookProcessor.extraEnv),
    ])
    error_message = "A key chart 2.0 retired reached the values tree: it fails the install rather than being ignored. See n8n.retiredKeys in the chart's templates/_helpers.tpl for each replacement."
  }
}

run "no_retired_chart_1_x_key_is_rendered_on_the_external_backends" {
  command = plan

  variables {
    postgres_backend                      = "external"
    db_host                               = "postgres.internal.example.com"
    db_user                               = "n8n_app"
    db_name                               = "n8n_prod"
    db_password                           = "not-a-real-password"
    db_postgresdb_ssl_enabled             = true
    db_postgresdb_ssl_reject_unauthorized = true
    db_postgresdb_ssl_ca_pem              = "-----BEGIN CERTIFICATE-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END CERTIFICATE-----"

    redis_backend                    = "external"
    redis_host                       = "redis.internal.example.com"
    redis_username                   = "n8n"
    redis_auth_token                 = "not-a-real-token"
    redis_transit_encryption_enabled = true
    redis_key_prefix                 = "tenant-a"

    k8s_keda_installed                = true
    n8n_network_policy_enabled        = true
    n8n_queue_worker_lock_duration    = 20000
    n8n_queue_worker_lock_renew_time  = 5000
    n8n_queue_worker_stalled_interval = 15000
    n8n_redis_timeout_threshold       = 20000
  }

  assert {
    condition = alltrue([
      !can(local.k8s_values_final.config.extraEnv),
      !can(local.k8s_values_final.config.extraEnvFrom),
      !can(local.k8s_values_final.database.ssl.key),
      !can(local.k8s_values_final.database.useExternal),
      !can(local.k8s_values_final.executions.concurrency),
      !can(local.k8s_values_final.executions.extraEnv),
      !can(local.k8s_values_final.ingress.sticky),
      !can(local.k8s_values_final.ingress.webhookProcessor),
      !can(local.k8s_values_final.queueMode.workerExtraEnv),
      !can(local.k8s_values_final.redis.extraEnv),
      !can(local.k8s_values_final.redis.useExternal),
      !can(local.k8s_values_final.redis.worker.maxStalledCount),
      !can(local.k8s_values_final.s3),
      !can(local.k8s_values_final.secretRefs.env),
      !can(local.k8s_values_final.securityContext),
      !can(local.k8s_values_final.serviceAccount.awsRoleArn),
      !can(local.k8s_values_final.taskRunners.authToken.value),
      !can(local.k8s_values_final.taskRunners.broker),
      !can(local.k8s_values_final.taskRunners.extraEnv),
      !can(local.k8s_values_final.taskRunners.nativePythonRunner),
      !can(local.k8s_values_final.webhook.extraEnv),
      !can(local.k8s_values_final.webhook.timeout),
      !can(local.k8s_values_final.webhookProcessor.extraEnv),
    ])
    error_message = "A key chart 2.0 retired reached the values tree on the external backends: it fails the install rather than being ignored. See n8n.retiredKeys in the chart's templates/_helpers.tpl."
  }

  # Sanity: this run reaches the values that used to carry retired siblings, so
  # the absence above is about the module and not about an empty tree.
  assert {
    condition     = local.k8s_values_final.database.ssl.enabled == true && local.k8s_values_final.redis.tls == true
    error_message = "The external-backend run must actually render database.ssl and redis.tls."
  }
}

# ══ n8n-io/terraform-aws-n8n#224: Helm atomic opt-in and the task timeout ════
# Two defaults follow the chart 2.0 upgrade guide. The n8n Helm release no longer
# rolls itself back (n8n_helm_atomic, false), and the Code node task timeout is
# n8n's own again (n8n_task_runner_timeout, null). These runs sit apart from the
# chart 2.0 ones above so the two changes can be committed separately.

# ── n8n_helm_atomic ─────────────────────────────────────────────────────────
# A Helm rollback restores the Kubernetes objects but never the database, so
# rolling back automatically after a newer n8n has migrated it can leave the
# older n8n on a schema it cannot run on: n8n 3.0's first start is one such
# one-way migration. These are top-level helm_release arguments, known at plan,
# unlike the values.

run "helm_atomic_is_off_by_default" {
  command = plan

  assert {
    condition     = var.n8n_helm_atomic == false && helm_release.n8n.atomic == false
    error_message = "n8n_helm_atomic must default to false, and the n8n release must follow it."
  }

  assert {
    condition     = helm_release.n8n.cleanup_on_fail == false
    error_message = "cleanup_on_fail must stay false whatever atomic is: Helm runs it before any rollback and it deletes every object the failed revision created, including the ConfigMaps and Secrets the updated Deployments already reference."
  }
}

run "helm_atomic_true_turns_on_atomic_only" {
  command = plan

  variables {
    n8n_helm_atomic = true
    redis_backend   = "valkey"
  }

  assert {
    condition     = helm_release.n8n.atomic == true
    error_message = "n8n_helm_atomic = true must reach the n8n release's atomic argument."
  }

  assert {
    condition     = helm_release.n8n.cleanup_on_fail == false
    error_message = "n8n_helm_atomic must not switch cleanup_on_fail on: with atomic the rollback removes those objects anyway, so it adds nothing."
  }

  # The Valkey release is not governed by the input: it holds a queue, not a
  # migrated database, and keeps its own atomic install.
  assert {
    condition     = alltrue([for r in helm_release.valkey : r.atomic && r.cleanup_on_fail])
    error_message = "n8n_helm_atomic must leave helm_release.valkey atomic with cleanup_on_fail."
  }
}

# ── n8n_task_runner_timeout ─────────────────────────────────────────────────
# n8n 3.0 lowered the Code node task timeout default to 60 seconds, and the
# runner applies the limit as well as n8n, so a set value has to reach both: the
# n8n containers through env.shared and the sidecar through env.taskRunner,
# which env.shared does not reach. The module used to pin 300, n8n 2.x's
# default, so an upgrade could not move it; it now follows n8n, and the input is
# the lever for a caller who needs longer tasks.

run "task_runner_timeout_is_left_to_n8n_by_default" {
  command = plan

  assert {
    condition     = var.n8n_task_runner_timeout == null
    error_message = "n8n_task_runner_timeout must default to null so n8n's own default (60 seconds on n8n 3.x) applies."
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_RUNNERS_TASK_TIMEOUT"))
    error_message = "A null timeout must omit N8N_RUNNERS_TASK_TIMEOUT from env.shared."
  }

  assert {
    condition     = !contains(keys(local.n8n_env_task_runner), "N8N_RUNNERS_TASK_TIMEOUT")
    error_message = "A null timeout must omit N8N_RUNNERS_TASK_TIMEOUT from env.taskRunner as well, or the runner enforces a limit n8n does not."
  }

  # The request timeout is a different setting, and keeps its own default.
  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_RUNNERS_TASK_REQUEST_TIMEOUT", null) == tostring(var.n8n_task_runner_request_timeout))
    error_message = "Leaving the task timeout null must not drop the request timeout."
  }
}

run "task_runner_timeout_reaches_the_n8n_containers_and_the_runner_sidecar" {
  command = plan

  variables {
    n8n_task_runner_timeout = 900
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_RUNNERS_TASK_TIMEOUT", null) == "900")
    error_message = "n8n_task_runner_timeout must reach env.shared, which every n8n container loads."
  }

  assert {
    condition     = local.n8n_env_task_runner["N8N_RUNNERS_TASK_TIMEOUT"] == "900"
    error_message = "n8n_task_runner_timeout must reach env.taskRunner: env.shared does not reach the runner sidecar, which applies the limit too."
  }

  assert {
    condition     = !contains(keys(local.n8n_env_worker), "N8N_RUNNERS_TASK_TIMEOUT")
    error_message = "The timeout must not repeat in env.worker, which would shadow env.shared without saying so."
  }
}

# Callers who relied on the old pin set it themselves.
run "task_runner_timeout_accepts_the_old_module_default" {
  command = plan

  variables {
    n8n_task_runner_timeout = 300
  }

  assert {
    condition     = nonsensitive(lookup(local.n8n_env_shared, "N8N_RUNNERS_TASK_TIMEOUT", null) == "300") && local.n8n_env_task_runner["N8N_RUNNERS_TASK_TIMEOUT"] == "300"
    error_message = "300 must still be expressible, in both env maps."
  }
}

run "task_runner_timeout_renders_nothing_with_task_runners_off" {
  command = plan

  variables {
    n8n_task_runners_enabled = false
    n8n_task_runner_timeout  = 300
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "N8N_RUNNERS_TASK_TIMEOUT")) && !contains(keys(local.n8n_env_task_runner), "N8N_RUNNERS_TASK_TIMEOUT")
    error_message = "With task runners off there is no sidecar and nothing for the timeout to bound: neither env map may carry it."
  }
}

run "task_runner_timeout_rejects_zero" {
  command = plan

  variables {
    n8n_task_runner_timeout = 0
  }

  expect_failures = [var.n8n_task_runner_timeout]
}

run "task_runner_timeout_rejects_a_negative_value" {
  command = plan

  variables {
    n8n_task_runner_timeout = -5
  }

  expect_failures = [var.n8n_task_runner_timeout]
}

# Pruning is a chart value (executions.pruning.enabled), never an env entry:
# chart 2.0 computes EXECUTIONS_DATA_PRUNE from it and fails the render on a
# duplicate in an env map.
run "pruning_off_is_a_chart_value_and_not_an_env_entry" {
  command = plan

  variables {
    n8n_pruning_enabled = false
  }

  assert {
    condition     = local.k8s_values_final.executions.pruning.enabled == false
    error_message = "n8n_pruning_enabled = false must reach executions.pruning.enabled."
  }

  assert {
    condition     = nonsensitive(!contains(keys(local.n8n_env_shared), "EXECUTIONS_DATA_PRUNE")) && !contains(keys(local.n8n_env_worker), "EXECUTIONS_DATA_PRUNE")
    error_message = "EXECUTIONS_DATA_PRUNE is computed by the chart from executions.pruning.enabled; an env entry would fail its render."
  }
}
