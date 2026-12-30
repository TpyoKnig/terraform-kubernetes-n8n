# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

# Shard 1 of 4 of the root suite (ingress, workload controls, Redis, volumes, SMTP and telemetry).
# Every tests/*.tftest.hcl must be listed in tests/scripts/test-shards.sh.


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