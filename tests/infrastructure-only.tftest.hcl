# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

# create_n8n_workload: infrastructure-only mode. Ported from
# n8n-io/terraform-aws-n8n#217 and #233, with the boundary moved for this
# module (docs/infrastructure-only.md): the backing services and the Secrets
# n8n reads stay, the n8n application does not.
#
# Run: terraform test
#   (from the module root)

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  n8n_domain               = "n8n.test.example.com"
  cnpg_backup_acknowledged = true
}

# ── Default path ──────────────────────────────────────────────────────────────

run "the_default_deploys_n8n" {
  command = plan

  variables {
    k8s_keda_installed     = true
    n8n_image_pull_secrets = ["registry-creds"]

    n8n_task_runner_image_repository = "myregistry.example.com/runners"
    n8n_binary_data_mode             = "filesystem"
    n8n_binary_data_path             = "/opt/n8n-shared"
    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
    metrics_lan_expose = { enabled = true }
  }

  assert {
    condition     = var.create_n8n_workload == true
    error_message = "create_n8n_workload must default to true so existing deployments plan unchanged."
  }

  assert {
    condition = alltrue([
      length(helm_release.n8n) == 1,
      length(kubernetes_pod_disruption_budget_v1.n8n_webhook) == 1,
      length(kubernetes_pod_disruption_budget_v1.n8n_worker) == 1,
      length(kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor) == 1,
      length(kubernetes_config_map_v1.task_runners_config) == 1,
      length(kubernetes_config_map_v1.n8n_binary_data) == 1,
      length(kubernetes_service_account_v1.n8n) == 1,
      length(kubernetes_service_v1.n8n_main_metrics_lan) == 1,
    ])
    error_message = "With the default, every n8n application object must be planned."
  }

  assert {
    condition     = length(nonsensitive(output.n8n_helm_values)) >= 1 && output.n8n_chart_version == var.n8n_chart_version && output.n8n_chart_repository == var.n8n_chart_repository
    error_message = "The chart and values outputs are populated in both modes."
  }
}

# ── Infrastructure-only mode ──────────────────────────────────────────────────

run "false_keeps_the_backing_services_and_secrets" {
  command = plan

  variables {
    create_n8n_workload = false
  }

  assert {
    condition = alltrue([
      length(kubernetes_namespace_v1.n8n) == 1,
      length(kubectl_manifest.cnpg_cluster) == 1,
      length(kubernetes_job_v1.cnpg_ready) == 1,
      length(helm_release.valkey) == 1,
      length(kubernetes_secret_v1.valkey_auth) == 1,
      length(kubernetes_secret.n8n) == 1,
      length(kubernetes_secret_v1.n8n_task_runner_token) == 1,
    ])
    error_message = "Infrastructure-only mode must still create the namespace, the CNPG Cluster and its readiness Job, Valkey and its Secret, and the Secrets the n8n release reads."
  }
}

run "false_skips_the_n8n_application" {
  command = plan

  variables {
    create_n8n_workload    = false
    k8s_keda_installed     = true
    n8n_image_pull_secrets = ["registry-creds"]

    n8n_task_runner_image_repository = "myregistry.example.com/runners"
    n8n_binary_data_mode             = "filesystem"
    n8n_binary_data_path             = "/opt/n8n-shared"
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
      length(helm_release.n8n) == 0,
      length(kubernetes_pod_disruption_budget_v1.n8n_webhook) == 0,
      length(kubernetes_pod_disruption_budget_v1.n8n_worker) == 0,
      length(kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor) == 0,
      length(kubernetes_ingress_v1.n8n_webhook_supplementary) == 0,
      length(kubernetes_config_map_v1.task_runners_config) == 0,
      length(kubernetes_config_map_v1.n8n_binary_data) == 0,
      length(kubernetes_service_account_v1.n8n) == 0,
    ])
    error_message = "Infrastructure-only mode must create none of the n8n application objects."
  }
}

run "false_skips_the_metrics_lan_service" {
  command = plan

  variables {
    create_n8n_workload = false
    metrics_lan_expose  = { enabled = true }
  }

  assert {
    condition     = length(kubernetes_service_v1.n8n_main_metrics_lan) == 0
    error_message = "The metrics LAN Service selects n8n's main pod and must not be created without the release."
  }

  # The warning that says so.
  expect_failures = [check.infrastructure_only_ignores_metrics_lan_expose]
}

run "false_does_not_create_the_namespace_when_the_caller_owns_it" {
  command = plan

  variables {
    create_n8n_workload = false
    create_namespace    = false
  }

  assert {
    condition     = length(kubernetes_namespace_v1.n8n) == 0 && output.namespace == "n8n"
    error_message = "create_namespace keeps its meaning in infrastructure-only mode."
  }
}

# What the skipped objects would have held reaches the caller as outputs.
run "false_still_renders_the_values_and_the_objects_the_caller_must_create" {
  command = plan

  variables {
    create_n8n_workload    = false
    n8n_image_pull_secrets = ["registry-creds"]

    n8n_task_runner_image_repository = "myregistry.example.com/runners"
    n8n_binary_data_mode             = "filesystem"
    n8n_binary_data_path             = "/opt/n8n-shared"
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
    condition     = local.n8n_helm_values[0] == yamlencode(local.k8s_values_final)
    error_message = "n8n_helm_values must be exactly the values the module's own release receives."
  }

  assert {
    condition     = contains(keys(output.n8n_config_maps), "n8n-binary-data") && output.n8n_config_maps["n8n-binary-data"].N8N_DEFAULT_BINARY_DATA_MODE == "filesystem" && contains(keys(output.n8n_config_maps["${local.cnpg_release_name}-task-runners"]), "n8n-task-runners.json")
    error_message = "n8n_config_maps must carry the data of every ConfigMap the release references."
  }

  assert {
    condition     = output.n8n_service_account.name == "n8n-pull" && join(",", output.n8n_service_account.image_pull_secrets) == "registry-creds"
    error_message = "n8n_service_account must name the account the values point at, and its pull Secrets."
  }
}

run "filesystem_values_cannot_override_the_managed_shared_config_map_reference" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
    n8n_extra_helm_values = <<-YAML
      env:
        shared:
          N8N_DEFAULT_BINARY_DATA_MODE:
            configMapKeyRef:
              name: other-config
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "filesystem_values_cannot_override_the_managed_worker_config_map_reference" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
    n8n_extra_helm_values = <<-YAML
      env:
        worker:
          N8N_DEFAULT_BINARY_DATA_MODE: filesystem
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "filesystem_values_cannot_override_storage_path_in_shared_env" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
    n8n_extra_helm_values = <<-YAML
      env:
        shared:
          N8N_STORAGE_PATH: /unexpected
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "filesystem_values_cannot_clear_storage_path_in_worker_env" {
  command = plan

  variables {
    create_n8n_workload  = false
    n8n_binary_data_mode = "filesystem"
    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
    n8n_extra_helm_values = <<-YAML
      env:
        worker:
          N8N_STORAGE_PATH: null
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "filesystem_values_reject_a_null_env_parent" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
    n8n_extra_helm_values = "env: null"
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "filesystem_values_reject_a_non_map_env_parent" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
    n8n_extra_helm_values = "env: []"
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "filesystem_values_reject_a_null_shared_env_map" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
    n8n_extra_helm_values = <<-YAML
      env:
        shared: null
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "filesystem_values_reject_a_non_map_shared_env" {
  command = plan

  variables {
    n8n_binary_data_mode = "filesystem"
    n8n_extra_volumes = [{
      name                    = "shared"
      persistent_volume_claim = { claim_name = "n8n-shared" }
    }]
    n8n_extra_volume_mounts = [{
      name       = "shared"
      mount_path = "/opt/n8n-shared"
      read_only  = false
    }]
    n8n_extra_helm_values = <<-YAML
      env:
        shared: []
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "the_default_exposes_no_service_account_without_pull_secrets" {
  command = plan

  assert {
    condition     = output.n8n_service_account == null && length(output.n8n_config_maps) == 1
    error_message = "With no pull secrets the chart owns the account, and only the task runner ConfigMap is in use at the defaults."
  }
}
run "extra_values_cannot_override_the_module_managed_service_account" {
  command = plan

  variables {
    n8n_image_pull_secrets = ["registry-creds"]
    n8n_image_repository   = "registry.example.com/n8n"
    n8n_extra_helm_values  = <<-YAML
      serviceAccount:
        name: other-account
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}
run "extra_values_cannot_disable_the_module_managed_service_account" {
  command = plan

  variables {
    n8n_image_pull_secrets = ["registry-creds"]
    n8n_image_repository   = "registry.example.com/n8n"
    n8n_extra_helm_values  = <<-YAML
      serviceAccount:
        create: false
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "extra_values_cannot_remove_the_module_managed_service_account" {
  command = plan

  variables {
    n8n_image_pull_secrets = ["registry-creds"]
    n8n_image_repository   = "registry.example.com/n8n"
    n8n_extra_helm_values  = <<-YAML
      serviceAccount: null
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}
run "extra_values_must_keep_the_module_managed_service_account_as_a_map" {
  command = plan

  variables {
    n8n_image_pull_secrets = ["registry-creds"]
    n8n_image_repository   = "registry.example.com/n8n"
    n8n_extra_helm_values  = <<-YAML
      serviceAccount: []
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}
run "extra_values_cannot_set_a_scalar_module_managed_service_account" {
  command = plan

  variables {
    n8n_image_pull_secrets = ["registry-creds"]
    n8n_image_repository   = "registry.example.com/n8n"
    n8n_extra_helm_values  = <<-YAML
      serviceAccount: disabled
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "extra_values_cannot_override_the_task_runner_config_map_name" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
    n8n_extra_helm_values    = <<-YAML
      taskRunners:
        customConfig:
          configMapName: other-config
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "extra_values_cannot_remove_the_task_runner_config" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
    n8n_extra_helm_values    = <<-YAML
      taskRunners:
        customConfig: null
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "extra_values_cannot_change_the_task_runner_config_map_key" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
    n8n_extra_helm_values    = <<-YAML
      taskRunners:
        customConfig:
          configMapKey: other-key
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "extra_values_cannot_disable_the_task_runner_config" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
    n8n_extra_helm_values    = <<-YAML
      taskRunners:
        customConfig:
          enabled: false
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}
run "extra_values_cannot_disable_module_managed_task_runners" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
    n8n_extra_helm_values    = <<-YAML
      taskRunners:
        enabled: false
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

run "extra_values_cannot_remove_the_task_runner_config_parent" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
    n8n_extra_helm_values    = <<-YAML
      taskRunners: null
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}
run "extra_values_must_keep_the_task_runner_config_parent_as_a_map" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
    n8n_extra_helm_values    = <<-YAML
      taskRunners: disabled
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}
run "extra_values_cannot_set_a_list_as_the_task_runner_config_parent" {
  command = plan

  variables {
    n8n_task_runners_enabled = true
    n8n_extra_helm_values    = <<-YAML
      taskRunners: []
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}

# ── The n8n 3.x image rule moves to the output ────────────────────────────────

run "false_rejects_an_n8n_2x_image_through_the_values_output" {
  command = plan

  variables {
    create_n8n_workload = false
    n8n_image_tag       = "2.49.6"
  }

  expect_failures = [output.n8n_helm_values]
}

run "false_accepts_an_n8n_3x_image" {
  command = plan

  variables {
    create_n8n_workload = false
    n8n_image_tag       = "3.4.1"
  }

  assert {
    condition     = length(local.n8n_helm_values) >= 1
    error_message = "An n8n 3.x image must be accepted in infrastructure-only mode."
  }
}
run "extra_values_cannot_override_the_checked_image_tag" {
  command = plan

  variables {
    n8n_image_tag         = "3.4.1"
    create_n8n_workload   = false
    n8n_extra_helm_values = <<-YAML
      image:
        tag: "2.49.6"
    YAML
  }

  expect_failures = [var.n8n_extra_helm_values]
}
run "default_path_rejects_extra_values_image_tag" {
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

run "true_still_rejects_an_n8n_2x_image_on_the_release" {
  command = plan

  variables {
    n8n_image_tag = "2.49.6"
  }

  expect_failures = [helm_release.n8n]
}

# ── Literal credentials on external backends (#233) ───────────────────────────

run "false_rejects_a_literal_db_password_on_an_external_database" {
  command = plan

  variables {
    create_n8n_workload = false
    postgres_backend    = "external"
    db_host             = "postgres.internal.example.com"
    db_password         = "not-a-real-password"
  }

  expect_failures = [var.db_password]
}

run "false_accepts_a_db_password_secret_ref_on_an_external_database" {
  command = plan

  variables {
    create_n8n_workload    = false
    postgres_backend       = "external"
    db_host                = "postgres.internal.example.com"
    db_password_secret_ref = { name = "my-db" }
  }

  assert {
    condition     = length(kubernetes_secret.n8n_db) == 0 && local.k8s_pg_secret_name == "my-db"
    error_message = "A referenced Secret replaces the module's, and the values name it."
  }
}

run "false_still_requires_a_db_credential_on_an_external_database" {
  command = plan

  variables {
    create_n8n_workload = false
    postgres_backend    = "external"
    db_host             = "postgres.internal.example.com"
  }

  expect_failures = [var.db_password_secret_ref]
}

run "false_rejects_a_literal_redis_auth_token_on_an_external_redis" {
  command = plan

  variables {
    create_n8n_workload = false
    redis_backend       = "external"
    redis_host          = "redis.internal.example.com"
    redis_auth_token    = "not-a-real-token"
  }

  expect_failures = [var.redis_auth_token]
}

run "false_accepts_a_redis_auth_token_secret_ref_on_an_external_redis" {
  command = plan

  variables {
    create_n8n_workload         = false
    redis_backend               = "external"
    redis_host                  = "redis.internal.example.com"
    redis_auth_token_secret_ref = { name = "my-redis" }
  }

  assert {
    condition     = length(kubernetes_secret.n8n_redis) == 0 && local.k8s_redis_secret_name == "my-redis"
    error_message = "A referenced Secret replaces the module's, and the values name it."
  }
}

# The rejection is scoped to the external paths and to the mode.
run "false_accepts_literals_where_the_backend_is_managed" {
  command = plan

  variables {
    create_n8n_workload = false
    db_password         = "ignored-on-cnpg"
    redis_auth_token    = "ignored-on-valkey"
  }

  assert {
    condition     = length(kubernetes_secret.n8n_db) == 0
    error_message = "db_password and redis_auth_token stay accepted (and ignored) on the managed backends."
  }
}

run "true_still_accepts_literals_on_external_backends" {
  command = plan

  variables {
    postgres_backend = "external"
    db_host          = "postgres.internal.example.com"
    db_password      = "not-a-real-password"
    redis_backend    = "external"
    redis_host       = "redis.internal.example.com"
    redis_auth_token = "not-a-real-token"
  }

  assert {
    condition     = length(kubernetes_secret.n8n_db) == 1 && length(kubernetes_secret.n8n_redis) == 1
    error_message = "With the default, an external backend's literal credential still gets the module's Secret."
  }
}
