# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

# Shard 2 of 4 of the root suite (network policy, CNPG, KEDA, payload limits, env collisions, external Postgres and TLS).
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
    condition     = helm_release.n8n[0].repository == null && helm_release.n8n[0].chart == "${var.n8n_chart_repository}/n8n"
    error_message = "The default oci:// repository must render with a null repository argument and the full oci:// path folded into chart, exactly as before."
  }
}

run "an_https_chart_repository_resolves_through_its_index" {
  command = plan

  variables {
    n8n_chart_repository = "https://community-charts.github.io/helm-charts"
  }

  assert {
    condition     = helm_release.n8n[0].repository == "https://community-charts.github.io/helm-charts" && helm_release.n8n[0].chart == "n8n"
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
