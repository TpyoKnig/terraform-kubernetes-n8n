# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

# Shard 3 of 4 of the root suite (runner repository, pod lifecycle, PgBouncer, CA bundle, DNS, credential overwrites).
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
# The ndots validation once chained || and &&, which Terraform before 1.12
# evaluated eagerly (the floor is 1.13, where both forms behave the same), so `tonumber(null)` failed the plan. Ported from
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