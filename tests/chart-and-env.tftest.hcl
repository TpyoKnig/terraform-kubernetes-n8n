# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

# Shard 4 of 4 of the root suite (sizing, labels, chart 2.x pins, task runners, env maps and the retired 1.x keys).
# Every tests/*.tftest.hcl must be listed in tests/scripts/test-shards.sh.


# Contract tests for the module's public inputs and the values tree it renders.
#
# Every provider is mocked, so these run with no cluster and no credentials:
# the point is to assert what the module *plans*, which is where the module's
# own logic lives. Behaviour that only shows up against a live API belongs in
# tests/scripts/smoke-test.sh instead.
#
# Run: terraform test
#   (from the module root - requires terraform >= 1.13)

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
run "the_chart_and_n8n_image_versions_are_pinned_independently" {
  command = plan

  assert {
    condition     = var.n8n_chart_version == "2.0.0"
    error_message = "n8n_chart_version must default to 2.0.0, the first stable release of chart 2."
  }

  # Chart 2.0.0's appVersion is 3.4.1, but the module pins n8n independently
  # so a chart bump cannot move the running application silently.
  assert {
    condition     = var.n8n_image_tag == "3.7.6"
    error_message = "n8n_image_tag must default to the pinned n8n release 3.7.6."
  }

  assert {
    condition     = helm_release.n8n[0].version == "2.0.0"
    error_message = "The n8n release must install the pinned chart version."
  }

  assert {
    condition     = local.k8s_values_image.image.tag == "3.7.6"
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
    condition     = helm_release.n8n[0].version == "2.1.0" && join(".", local.n8n_chart_version_parts) == "2.1.0"
    error_message = "A later chart 2.x minor must be accepted and installed as named."
  }

  assert {
    condition     = local.k8s_values_image.image.tag == "3.7.6"
    error_message = "Changing the chart version must not change the independently pinned n8n image tag."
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
    condition     = helm_release.n8n[0].version == "2.1.0-rc.1" && join(".", local.n8n_chart_version_parts) == "2.1.0-rc.1"
    error_message = "Only the 2.0.0 release candidates are refused; 2.1.0-rc.1 must be accepted."
  }
}

# ── n8n 2.x on chart 2.x ────────────────────────────────────────────────────
# Chart 2.x configures task runners the way n8n 3.x expects: an n8n 2.x main
# starts a runner anyway and stops at startup with a missing runner token, so the
# release would never become ready. The precondition on helm_release.n8n moves
# that failure to plan time for any pin that reads as a version below 3.0.

run "default_release_rejects_an_image_tag_overlay" {
  command = plan

  variables {
    n8n_image_tag         = "3.4.1"
    n8n_extra_helm_values = <<-YAML
      image:
        tag: "2.49.6"
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "infrastructure_only_rejects_an_image_tag_overlay_before_chart_install" {
  command = plan

  variables {
    create_n8n_workload   = false
    n8n_image_tag         = "3.4.1"
    n8n_extra_helm_values = <<-YAML
      image:
        tag: "2.49.6"
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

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
    condition     = local.n8n_image_version_core == ["2", "49"] && helm_release.n8n[0].version == "3.0.0"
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
    condition     = var.n8n_helm_atomic == false && helm_release.n8n[0].atomic == false
    error_message = "n8n_helm_atomic must default to false, and the n8n release must follow it."
  }

  assert {
    condition     = helm_release.n8n[0].cleanup_on_fail == false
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
    condition     = helm_release.n8n[0].atomic == true
    error_message = "n8n_helm_atomic = true must reach the n8n release's atomic argument."
  }

  assert {
    condition     = helm_release.n8n[0].cleanup_on_fail == false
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
