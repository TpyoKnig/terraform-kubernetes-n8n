# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

# ── Autoscaling capacity model ────────────────────────────────────────────────
# The autoscaler ceilings (n8n_webhook_hpa_max_replicas,
# n8n_worker_keda_max_replicas, or n8n_worker_keda_paused_replica_count while
# n8n_worker_keda_pause is true and it is larger) and the per-pod CPU requests have to be sized
# against what the cluster can actually schedule, and nothing in Kubernetes
# couples them. Set a ceiling above what the cluster can ever hold and the
# autoscalers still scale toward it: pods pile up Pending with "Insufficient
# cpu". That churn also delays rollouts, because a surging ReplicaSet competes
# for the same exhausted CPU.
#
# The locals below model the demand side of that arithmetic; supply is read from
# the cluster in modules/cluster-capacity, which warns at plan time. CPU is the
# binding constraint at the module's defaults; memory is modelled the same way
# in principle but is not what runs out first, so it is deliberately left out
# rather than half-modelled.

locals {
  # Kubernetes CPU quantities are either a core count ("1", "1.5") or millicores
  # ("500m"). Normalize to millicores so they can be summed.
  #
  # can() guards a quantity in a form this module cannot read. That drops
  # n8n_capacity_model_readable to false and the check below stays silent, rather
  # than failing the plan over an input Kubernetes itself would have rejected at
  # apply. Unreadable entries fall back to 0 rather than null, because a check
  # block evaluates its error_message alongside its condition and null operands
  # in the interpolated arithmetic would abort the plan outright.
  n8n_cpu_requests = {
    main = var.n8n_main_cpu_request
    # Workers carry a runner when enabled; webhook processors never do. Main
    # placement depends on the pinned chart, accounted for below.
    task_runner = var.n8n_task_runners_enabled ? var.n8n_task_runner_cpu_request : "0"
    webhook     = var.n8n_webhook_cpu_request
    worker      = var.n8n_worker_cpu_request
  }

  # Chart 1.12.0 and later (2.x included) drop the runner sidecar from main
  # whenever queueMode.enabled, which this module always sets:
  # n8n.mainTaskRunnersEnabled is `taskRunners.enabled and not
  # queueMode.enabled`, and deployment-main.yaml gates the container on it.
  # Charts below 1.12.0 render it unconditionally on main. A prerelease of
  # 1.12.0 or later is not read as covered: its topology is unverified, so it
  # keeps the conservative main-sidecar allowance, like the rest of this
  # module's chart-version gates. Reads n8n_chart_version_parts (locals.tf).
  n8n_chart_has_worker_only_runners = !strcontains(split("+", var.n8n_chart_version)[0], "-") && (
    tonumber(local.n8n_chart_version_parts[0]) > 1 || (
      tonumber(local.n8n_chart_version_parts[0]) == 1 && tonumber(local.n8n_chart_version_parts[1]) >= 12
    )
  )
  # A null queueMode overlay deletes the module's enabled value; count main's
  # runner in that case. Other overlays retain queueMode.enabled = true.
  n8n_queue_mode_enabled_after_overlay = try(local.n8n_extra_values_decoded.queueMode, true) == null ? false : try(local.n8n_extra_values_decoded.queueMode.enabled, true) == true
  n8n_main_task_runner_cpu_millis      = local.n8n_chart_has_worker_only_runners && local.n8n_queue_mode_enabled_after_overlay ? 0 : local.n8n_cpu_request_millis["task_runner"]

  n8n_cpu_requests_readable = alltrue([
    for quantity in values(local.n8n_cpu_requests) : can(tonumber(trimsuffix(quantity, "m")))
  ])

  n8n_cpu_request_millis = {
    for name, quantity in local.n8n_cpu_requests : name => (
      can(tonumber(trimsuffix(quantity, "m")))
      ? (endswith(quantity, "m") ? tonumber(trimsuffix(quantity, "m")) : tonumber(quantity) * 1000)
      : 0
    )
  }

  # The in-cluster backends are constant demand rather than autoscaled, but
  # they schedule out of the same allocatable CPU the ceilings above compete
  # for. Counted only while a sizing input is actually set (F-072): all three
  # default null, which renders no resources block at all (see
  # postgres_cnpg.tf / redis_valkey.tf), so a fully unset backend contributes
  # nothing here either, matching the rendered reality rather than assuming a
  # size nobody asked for. Zero on the external paths too, where the demand
  # is not this cluster's problem.
  #
  # Falls back to the limit when only `*_cpu_limit` is set: the Kubernetes
  # API defaults an omitted request to the limit, so that is what actually
  # gets scheduled, and counting 0 there would undercount both this peak
  # figure and the capacity-diagnostic warning below it.
  n8n_backend_cpu_requests = {
    postgres = local.cnpg_enabled && (var.cnpg_cpu_request != null || var.cnpg_cpu_limit != null) ? coalesce(var.cnpg_cpu_request, var.cnpg_cpu_limit) : null
    pooler   = local.cnpg_pooler_enabled && (var.cnpg_pooler_cpu_request != null || var.cnpg_pooler_cpu_limit != null) ? coalesce(var.cnpg_pooler_cpu_request, var.cnpg_pooler_cpu_limit) : null
    valkey   = local.valkey_enabled && (var.valkey_cpu_request != null || var.valkey_cpu_limit != null) ? coalesce(var.valkey_cpu_request, var.valkey_cpu_limit) : null
  }

  n8n_backend_cpu_request_millis = {
    for name, quantity in local.n8n_backend_cpu_requests : name => (
      quantity == null ? 0 : (
        can(tonumber(trimsuffix(quantity, "m")))
        ? (endswith(quantity, "m") ? tonumber(trimsuffix(quantity, "m")) : tonumber(quantity) * 1000)
        : 0
      )
    )
  }

  # The worker Deployment's ceiling as the capacity and connection-budget
  # checks model it. While n8n_worker_keda_pause is true on the KEDA path,
  # KEDA holds the worker Deployment at n8n_worker_keda_paused_replica_count,
  # which may exceed n8n_worker_keda_max_replicas. A null count freezes workers
  # at their current count, which the model assumes is within the maximum: an
  # assumption, not a guarantee, since workers held at a larger explicit count
  # stay there if the count is cleared while the pause is still on. A count
  # set without pause, or without KEDA (no ScaledObject exists to carry it), is
  # inert and not counted. Shared with postgres_cnpg.tf's connection budget.
  n8n_worker_modeled_max_replicas = max(
    var.n8n_worker_keda_max_replicas,
    var.k8s_keda_installed && var.n8n_worker_keda_pause ? coalesce(var.n8n_worker_keda_paused_replica_count, 0) : 0,
  )

  # queueMode.workerReplicaCount. The chart gates both the worker Deployment
  # and the worker ScaledObject on `gt (int workerReplicaCount) 0`, so passing a
  # floor of 0 straight through rendered neither. Floored at 1 here so both
  # always render; keda.worker.minReplicaCount keeps the caller's raw floor
  # (locals.tf), so KEDA itself scales the Deployment to zero.
  n8n_worker_replica_count = max(1, var.n8n_worker_keda_min_replicas)

  # What the n8n app pods (main, task runner, worker, webhook) and backend pods
  # (postgres, pooler, valkey) request when every autoscaler sits at its
  # ceiling simultaneously. Not a forecast: the point is that this number must
  # be schedulable at all, because each autoscaler can independently reach its
  # own maximum.
  n8n_peak_cpu_request_millis = local.n8n_cpu_requests_readable ? (
    1 * (local.n8n_cpu_request_millis["main"] + local.n8n_main_task_runner_cpu_millis) +
    local.n8n_worker_modeled_max_replicas * (local.n8n_cpu_request_millis["worker"] + local.n8n_cpu_request_millis["task_runner"]) +
    var.n8n_webhook_hpa_max_replicas * local.n8n_cpu_request_millis["webhook"] +
    var.cnpg_instances * local.n8n_backend_cpu_request_millis["postgres"] +
    var.cnpg_pooler_instances * local.n8n_backend_cpu_request_millis["pooler"] +
    local.n8n_backend_cpu_request_millis["valkey"]
  ) : 0
}

# The chart only renders autoscaling.keda.sh/paused-replicas while the worker
# ScaledObject is paused (templates/_helpers.tpl, n8n.kedaAnnotations), so a
# held count set without pause is silently inert.
check "worker_keda_paused_replica_count_requires_pause" {
  assert {
    condition     = var.n8n_worker_keda_paused_replica_count != null ? var.n8n_worker_keda_pause : true
    error_message = "n8n_worker_keda_paused_replica_count is set while n8n_worker_keda_pause is false. The chart only renders autoscaling.keda.sh/paused-replicas while the worker ScaledObject is paused, so the count is inert. Set n8n_worker_keda_pause = true or clear the count."
  }
}

# Pause is a KEDA ScaledObject annotation. Without k8s_keda_installed the
# chart's CPU HPA scales workers and local.k8s_values_keda renders nothing, so
# the pause never reaches the cluster.
check "worker_keda_pause_requires_keda" {
  assert {
    condition     = var.n8n_worker_keda_pause ? var.k8s_keda_installed : true
    error_message = "n8n_worker_keda_pause is true but k8s_keda_installed is false. The pause is an annotation on the worker KEDA ScaledObject, which is only rendered when KEDA is attested; the CPU HPA the chart uses otherwise has no pause, so workers keep autoscaling. Set k8s_keda_installed = true or clear n8n_worker_keda_pause."
  }
}

# ── Cluster capacity diagnostic ────────────────────────────
# local.n8n_peak_cpu_request_millis above sums the app pods (main, worker,
# webhook) at their ceilings plus the postgres/pooler/valkey terms whenever
# that backend's sizing inputs are set, so demand is not backend-independent
# once any of those is configured. Only supply is derived separately: it
# moves into the submodule, which reads the cluster's own allocatable CPU
# instead of deriving a vCPU count from an instance type that has no meaning
# here.
#
# The count is the whole reason this is a submodule rather than another check
# block in this file. Terraform rejects count and for_each inside a check
# block's nested data block, and k8s_capacity_check_enabled has to be able to
# remove the node read entirely rather than merely silence the warning. See modules/cluster-capacity/main.tf for the rest of the reasoning.

module "cluster_capacity" {
  count  = var.k8s_capacity_check_enabled ? 1 : 0
  source = "./modules/cluster-capacity"

  model_readable          = local.n8n_cpu_requests_readable
  peak_cpu_request_millis = local.n8n_peak_cpu_request_millis

  demand_breakdown = join("", [
    "main 1 × ${local.n8n_cpu_request_millis["main"] + local.n8n_main_task_runner_cpu_millis}m, ",
    "worker ${local.n8n_worker_modeled_max_replicas} × ${local.n8n_cpu_request_millis["worker"] + local.n8n_cpu_request_millis["task_runner"]}m",
    local.n8n_worker_modeled_max_replicas > var.n8n_worker_keda_max_replicas ? " (the paused count, held while n8n_worker_keda_pause is true, is above n8n_worker_keda_max_replicas ${var.n8n_worker_keda_max_replicas}; lower n8n_worker_keda_paused_replica_count too)" : "",
    ", ",
    "webhook ${var.n8n_webhook_hpa_max_replicas} × ${local.n8n_cpu_request_millis["webhook"]}m",
    local.n8n_backend_cpu_requests["postgres"] != null ? ", postgres ${var.cnpg_instances} × ${local.n8n_backend_cpu_request_millis["postgres"]}m" : "",
    local.n8n_backend_cpu_requests["pooler"] != null ? ", pooler ${var.cnpg_pooler_instances} × ${local.n8n_backend_cpu_request_millis["pooler"]}m" : "",
    local.n8n_backend_cpu_requests["valkey"] != null ? ", valkey 1 × ${local.n8n_backend_cpu_request_millis["valkey"]}m" : "",
  ])

  # No explicit `providers` map, deliberately. Passing one makes this module
  # stop inheriting its own providers implicitly, and every example then fails
  # with "module.n8n expects to inherit a configuration for provider
  # hashicorp/kubernetes ... but the root module doesn't pass a configuration
  # under that name" - a breaking change for every existing caller. The
  # submodule declares kubernetes in its own required_providers and inherits the
  # default configuration, which is the one this module already uses.
}

# ── Advisory: webhook resources vs. reinstall_missing_packages ────────────────
# With n8n_reinstall_missing_packages = true, every pod (main, worker, webhook
# processor) runs npm installs at boot, and n8n rebroadcasts installs to every
# pod via pubsub, so a rolling restart makes every webhook pod install
# repeatedly at once. Against the webhook processor's low default resources
# this produces two production failure modes: CPU spikes read as 200-300% of
# the request and drive the CPU-based HPA above into a scale-up-on-every-rollout
# loop, and concurrent installs plus the n8n baseline exceed a 1Gi memory limit,
# OOMKilling pods mid-install into a reinstall/broadcast crash loop that can
# leave corrupted package directories behind.
#
# This only warns: the thresholds below are one operator's stable production
# values, not a hard requirement, and n8n_reinstall_missing_packages defaults to
# false, so most callers never hit this. See docs/troubleshooting.md.

locals {
  # can() still turns an unparseable quantity into "unreadable" rather than a
  # plan-time error, because this check exists to warn rather than to validate
  # quantity syntax. The variables now carry that validation themselves, so the
  # null branches below are unreachable for any value that reaches this far;
  # they stay as the belt to the validation's braces.
  n8n_webhook_cpu_millis = {
    for name, quantity in {
      request = var.n8n_webhook_cpu_request
      limit   = var.n8n_webhook_cpu_limit
      } : name => can(regex("^[0-9]+(\\.[0-9]+)?m?$", quantity)) ? (
      endswith(quantity, "m") ? tonumber(trimsuffix(quantity, "m")) : tonumber(quantity) * 1000
    ) : null
  }

  # Mebibytes per Kubernetes memory suffix. Written out rather than computed so
  # the decimal suffixes are visibly not their binary namesakes: 1G is
  # 1,000,000,000 bytes, which is 953.674...Mi, not 1024Mi. Previously only Mi
  # and Gi parsed, and every other valid suffix fell through to null, which
  # silenced the advisory below on a configuration that was perfectly legal.
  memory_mebibytes_per_suffix = {
    "Ki" = 1 / 1024
    "Mi" = 1
    "Gi" = 1024
    "Ti" = 1024 * 1024
    "k"  = 1000 / 1048576
    "M"  = 1000000 / 1048576
    "G"  = 1000000000 / 1048576
    "T"  = 1000000000000 / 1048576
  }

  n8n_webhook_memory_mebibytes = {
    for name, quantity in {
      request = var.n8n_webhook_memory_request
      limit   = var.n8n_webhook_memory_limit
      } : name => can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", quantity)) ? (
      tonumber(regex("^[0-9]+(?:\\.[0-9]+)?", quantity)) * lookup(
        local.memory_mebibytes_per_suffix,
        replace(quantity, "/^[0-9]+(?:\\.[0-9]+)?/", ""),
        # No suffix at all means plain bytes.
        1 / 1048576,
      )
    ) : null
  }

  n8n_webhook_resources_readable = alltrue([
    for v in concat(values(local.n8n_webhook_cpu_millis), values(local.n8n_webhook_memory_mebibytes)) : v != null
  ])

  # Thresholds are one operator's stable production values as reported against
  # this failure mode: CPU 800m request / 1500m limit, memory 1Gi request /
  # 2Gi limit. The module's own defaults
  # (300m/800m CPU, 512Mi/1Gi memory) sit below all four, which is deliberate:
  # this check exists because those defaults are the ones that failed.
  n8n_webhook_resources_sized_for_reinstall = local.n8n_webhook_resources_readable ? (
    local.n8n_webhook_cpu_millis["request"] >= 800 &&
    local.n8n_webhook_cpu_millis["limit"] >= 1500 &&
    local.n8n_webhook_memory_mebibytes["request"] >= 1024 &&
    local.n8n_webhook_memory_mebibytes["limit"] >= 2048
  ) : true
}

check "webhook_resources_sized_for_reinstall_missing_packages" {
  assert {
    condition = var.n8n_reinstall_missing_packages ? local.n8n_webhook_resources_sized_for_reinstall : true
    error_message = join("", [
      "n8n_reinstall_missing_packages is true, but the webhook processor's CPU/memory requests and limits ",
      "(currently ${var.n8n_webhook_cpu_request}/${var.n8n_webhook_cpu_limit} CPU, ",
      "${var.n8n_webhook_memory_request}/${var.n8n_webhook_memory_limit} memory) are below the values known to ",
      "survive it in production. Every pod reinstalls community packages on boot and n8n rebroadcasts installs ",
      "to all pods, so a rolling restart makes every webhook pod install repeatedly at once: CPU spikes to ",
      "200-300% of a low request (driving the CPU-based HPA into a scale-up-on-every-rollout loop), and ",
      "concurrent installs plus the n8n baseline can exceed a low memory limit and OOMKill pods mid-install into ",
      "a reinstall/broadcast crash loop. Raise n8n_webhook_cpu_request/limit to at least 800m/1500m and ",
      "n8n_webhook_memory_request/limit to at least 1Gi/2Gi. See docs/troubleshooting.md.",
    ])
  }
}

# ── Webhook-processor HPA the chart is told not to render ─────────────────────
# On the KEDA path the module creates the webhook HPA itself and switches the
# chart's off (hpa.webhookProcessor.enabled, locals.tf k8s_values_hpa). The
# reason has changed between chart lines. Chart 1.x gated its own webhook HPA
# on `not .Values.keda.enabled` (templates/hpa-webhook-processor.yaml), on the
# assumption that turning KEDA on means every pool moves to a ScaledObject, so
# attesting KEDA left the webhook processors with no autoscaler at all. Chart
# 2.0 gates it on `not kedaScalerEnabled` instead, which is true only where KEDA
# really scales the webhook processors: the chart's webhook ScaledObject needs
# `keda.webhookProcessor.enabled`, which defaults to false, and this module
# deliberately leaves it there. Queue depth is the wrong signal for webhook
# processors: they are an HTTP ingest tier, and the Bull queue they write into
# is drained by workers, so a deep queue means "add workers", never "add
# webhook receivers". Sizing the ingest tier on it would scale up the pods that
# are keeping up and leave the ones that are not. So chart 2.0 would render its
# own CPU HPA beside this one, two controllers on one Deployment, unless the
# module turns it off, which k8s_values_hpa does while k8s_keda_installed.
#
# Why this resource exists at all rather than leaving the chart's HPA on both
# paths: the chart's HPA template has no behavior block, so
# n8n_webhook_hpa_scale_up_stabilization_window_seconds has no way into it
# (chart 2.0's schema rejects the key, and chart 1.x ignored it silently).
# Found on a live cluster in the 1.x era; the values-level tests could not see
# it, because the values were right and the chart's own condition was the
# problem. Same shape as kubernetes_ingress_v1.n8n_mcp: render what the chart
# will not.
#
# Only created on the KEDA path. Off it, the chart's own HPA is the one and two
# controllers on one Deployment would fight over the replica count.
#
# Also gated on n8n_webhook_hpa_enabled, which is the input's whole documented
# purpose: "bring your own autoscaling policy". Off the KEDA path the input
# feeds the chart's hpa.webhookProcessor.enabled and the chart honours it; on
# the KEDA path the same input gates this resource, so turning it off removes
# the module's HPA, and a caller who attached their own VPA or custom-metrics
# HPA does not get it fighting this one over the same Deployment, which is the
# dual-ownership the KEDA branch is otherwise careful to avoid.
resource "kubernetes_horizontal_pod_autoscaler_v2" "n8n_webhook_processor" {
  count = var.create_n8n_workload && var.k8s_keda_installed && var.n8n_webhook_hpa_enabled ? 1 : 0

  metadata {
    name      = "${local.n8n_webhook_service_name}-supplementary"
    namespace = local.namespace_name
    labels = {
      "app.kubernetes.io/name"       = "n8n"
      "app.kubernetes.io/component"  = "webhook-processor"
      "app.kubernetes.io/managed-by" = "Terraform"
    }
  }

  spec {
    scale_target_ref {
      api_version = "apps/v1"
      kind        = "Deployment"
      name        = local.n8n_webhook_service_name
    }

    min_replicas = var.n8n_webhook_hpa_min_replicas
    max_replicas = var.n8n_webhook_hpa_max_replicas

    metric {
      type = "Resource"
      resource {
        name = "cpu"
        target {
          type                = "Utilization"
          average_utilization = var.n8n_webhook_hpa_cpu_threshold
        }
      }
    }

    # Matches the chart's own webhook behaviour block: a webhook burst needs
    # capacity now, and the default 0s stabilisation window spends none
    # waiting. Driven by the same input the chart's own HPA path reads, so the
    # setting behaves identically whether or not KEDA is attested: this
    # autoscaler only exists because the chart renders no webhook HPA at all
    # while KEDA is enabled, and reading a hardcoded 0 here left
    # n8n_webhook_hpa_scale_up_stabilization_window_seconds silently dead on
    # exactly the path the troubleshooting guide tells callers to raise it on.
    behavior {
      scale_up {
        stabilization_window_seconds = var.n8n_webhook_hpa_scale_up_stabilization_window_seconds

        # Kubernetes' own defaults, restated because the provider requires at
        # least one policy once a behavior block is present.
        policy {
          type           = "Percent"
          value          = 100
          period_seconds = 15
        }

        policy {
          type           = "Pods"
          value          = 4
          period_seconds = 15
        }

        select_policy = "Max"
      }
    }
  }

  depends_on = [helm_release.n8n]
}
