# Shared responsibility

This module deploys an opinionated slice of n8n's workload onto a Kubernetes
cluster you already run: the namespace when `create_namespace` is true (the
default), Secrets, the n8n Helm release, the CloudNativePG `Cluster` and the
Valkey release when you pick the in-cluster defaults, the `Ingress` when you
ask for one, the worker `ScaledObject` when you attest KEDA, the
task-runner `ConfigMap` when task runners are enabled
(`n8n_task_runners_enabled`, the default), and two optional `LoadBalancer`
Services. It does not, and cannot, run the platform underneath that workload.
With `create_n8n_workload = false` the module stops after the namespace, the
backing services and the Secrets n8n reads, and you own installing and running
n8n itself ([`docs/infrastructure-only.md`](./infrastructure-only.md)).
This page collects the ownership boundaries that are otherwise scattered
across `AGENTS.md`'s "ownership boundary" section, the README's
[What this module does and does not own](../README.md#what-this-module-does-and-does-not-own)
and [Out of scope](../README.md#out-of-scope) sections, individual variable
descriptions, and [`docs/operations.md`](./operations.md), into one table so
anyone pricing or supporting a deployment on top of the module can find every
gap in one place.

The rule behind the split is ownership, not convenience, though the reason
differs by row. The platform components above (the cluster itself, the
ingress controller, cert-manager, the CloudNativePG operator, KEDA, the
default `StorageClass`, metrics-server) are each a cluster-wide singleton
serving every workload on the cluster: a module that installed one would
take responsibility for upgrading and destroying it on behalf of workloads
it cannot see; see `AGENTS.md` → "The ownership boundary, and why it sits
here". DNS, backup and restore, upgrades, monitoring, and support are not
singleton services; they stay caller-owned because there is no portable way
to automate them inside one module's `apply` (DNS, backup/restore,
migration rollback) or because they are platform/organizational concerns
this module never provides (monitoring, support).

| Area | What the module does | What the caller owns | Related input / doc |
|---|---|---|---|
| The cluster itself | Deploys onto a Kubernetes cluster reachable through the provider configuration you supply. Creates no cluster. | The cluster: control plane, nodes, CNI, and its ongoing lifecycle (upgrades, node replacement, etcd backups). There is no generic "create a Kubernetes cluster" resource that would work the same for Talos, kubeadm, k3s and every managed offering, so this is a permanent design property rather than a gap to close. | README → [Prerequisites](../README.md#prerequisites), [Out of scope](../README.md#out-of-scope) |
| Ingress controller | Renders an `Ingress` object (`create_ingress = true`, the default) against `k8s_ingress_class_name`, and a second `Ingress` the chart derives for the webhook path prefixes. | Installing and operating the ingress controller itself (ingress-nginx by default). With no controller listening for that class, the `Ingress` objects exist in the API but nothing serves traffic for them, and nothing in the apply reports that. | `create_ingress`, `k8s_ingress_class_name`; README → [Ingress, TLS and DNS](../README.md#ingress-tls-and-dns) |
| cert-manager and its `ClusterIssuer` | Names a `ClusterIssuer` in the `Ingress` annotation (`k8s_ingress_cluster_issuer`) and never looks at the certificate that comes out. | Installing cert-manager and creating the named `ClusterIssuer`. With neither present the annotation is inert and no certificate is ever issued; [`modules/tls-letsencrypt`](../modules/tls-letsencrypt/) creates a Let's Encrypt issuer if you have none, but is a separate, opt-in submodule because a `ClusterIssuer` is cluster-scoped and shared. | `k8s_ingress_cluster_issuer`, `modules/tls-letsencrypt/` |
| The CloudNativePG operator | Applies a `Cluster` custom resource (`postgres_backend = "cnpg"`, the default) describing instances, storage and bootstrap, through `kubectl_manifest` with server-side apply so the operator keeps field ownership of everything the manifest does not set. | Installing the CloudNativePG operator cluster-wide. Without it the CRD does not exist and the apply fails outright naming the unknown kind; with the operator present but its webhooks stale, the manifest is rejected or silently accepted and never reconciled, depending on exactly how it is unhealthy. | `postgres_backend`, `cnpg_*` inputs; `postgres_cnpg.tf` |
| KEDA | Renders a worker `ScaledObject` only when you attest the operator is installed (`k8s_keda_installed = true`). Otherwise the chart's CPU-based HPA scales workers instead. | Installing KEDA cluster-wide. This is an attestation, not a lookup: the module cannot verify KEDA is actually there, and a `ScaledObject` with no operator behind it never reconciles, with nothing failing to say so. Workers then sit at their floor forever. | `k8s_keda_installed`; README → [Autoscaling and capacity](../README.md#autoscaling-and-capacity) |
| Default `StorageClass` | Requests PVCs for the in-cluster CNPG and Valkey defaults, naming a class only when `cnpg_storage_class` / `valkey_storage_class` is set. | Providing a default `StorageClass` (or naming one explicitly) with a provisioner that actually binds. With no default and no class named, the PVC stays `Pending` and the pod that needs it never starts, which blocks n8n outright on the in-cluster backend defaults. | `cnpg_storage_class`, `valkey_storage_class` |
| metrics-server | Renders a CPU-based HPA on the worker pool whenever KEDA is not attested, and on the webhook-processor pool whenever `n8n_webhook_hpa_enabled` is true (the default, independent of KEDA). | Installing metrics-server (or another `metrics.k8s.io` provider). With none installed the HPA reports unknown metrics and never scales, quietly capping the pool at its floor. | `n8n_webhook_hpa_enabled`; README → [Autoscaling and capacity](../README.md#autoscaling-and-capacity) |
| DNS | Creates no DNS record anywhere, and documents the hostname(s) the `Ingress` answers on (`n8n_domain`, `n8n_additional_domains`). | Making the name resolve to whatever fronts the cluster: a tunnel, a public `LoadBalancer`, split-horizon DNS, a reverse proxy, an overlay network. There is no portable default, which is why the examples each work one strategy end to end rather than the module picking one. | README → [Ingress, TLS and DNS](../README.md#ingress-tls-and-dns); `examples/homelab-cloudflare/`, `examples/homelab-godaddy/` |
| Secrets and Terraform state | Generates, as Terraform-managed values: the n8n encryption key when neither `n8n_encryption_key` nor `n8n_encryption_key_secret_ref` is set, the Valkey default-user password when `redis_backend = "valkey"`, and the task-runner auth token (`random_password.task_runner_token`, written to the `n8n-task-runner-token` Secret: chart 2.0 never generates one itself). | Every generated or caller-supplied secret value this module does not receive through a `*_secret_ref` lands in Terraform state in plaintext: the generated encryption key, the generated task-runner token, `db_password` when supplied directly rather than via `db_password_secret_ref`, and `redis_auth_token` likewise. The Valkey default-user password (`random_password.valkey_default`) has no such escape: on the in-cluster `redis_backend = "valkey"` path the module always generates it and it always lands in state, since `redis_auth_token` / `redis_auth_token_secret_ref` apply only to the external Redis path. Restricting access to state, and to the namespace the module writes Secrets into, is the caller's job. CloudNativePG keeps its own app-user credentials out of Terraform's reach entirely, generating them straight into a Secret the module never reads. | `n8n_encryption_key`, `n8n_encryption_key_secret_ref`, `db_password_secret_ref`, `redis_auth_token_secret_ref`, `n8n_extra_env_from_secret` |
| Backup and restore | With `postgres_backend = "cnpg"`, passes `cnpg_backup` through to the Cluster's `spec.backup` when set (null by default); it does not create a `Backup` or `ScheduledBackup` resource. The Valkey queue is treated as disposable, not backed up at all. | The base backup a `Backup` or `ScheduledBackup` custom resource would take, restore drills, and backups for an external database or Redis brought via the `"external"` backend paths. A PVC alone is not a backup: `terraform destroy` plus a `StorageClass` reclaim policy of `Delete` is all that stands between the only Postgres copy and gone. | `cnpg_backup`, `cnpg_plugins`; [`docs/operations.md`](./operations.md#backups); README → [Out of scope](../README.md#out-of-scope) |
| Upgrades and migration rollback | Supports bumping `n8n_image_tag` / `n8n_chart_version` / `cnpg_postgres_image_tag` on an existing deployment, with per-version upgrade notes in the CHANGELOG and [`docs/upgrading-n8n.md`](./upgrading-n8n.md). | Database migration rollback on a failed n8n upgrade is not automatic (`n8n_helm_atomic` defaults to `false`, and a Helm rollback never restores the database): stop n8n and run `n8n db:revert` once per reversible migration, or restore the database backup taken before the upgrade. Some migrations are irreversible; check the release notes first. A Postgres major-version bump through `cnpg_postgres_image_tag` runs CNPG's in-place `pg_upgrade` job with the whole cluster offline for its duration; rehearse it somewhere that does not matter first. | [`docs/upgrading-n8n.md`](./upgrading-n8n.md), `cnpg_postgres_image_tag` |
| Monitoring and alerting | Wires n8n's Prometheus metrics endpoint (`n8n_metrics_enabled`) and OpenTelemetry tracing (`n8n_otel_*`) when the caller configures them. | The module installs no Prometheus, Grafana, Loki, OpenSearch, Datadog Agent, or any log shipper, and creates no dashboards or alerts. KEDA and metrics-server are load-bearing for autoscaling and are still the caller's to install, per the rows above. Scrape configuration and alerting are the caller's monitoring stack. | `n8n_metrics_enabled`, `n8n_otel_enabled`; README → [Out of scope](../README.md#out-of-scope) |
| Support boundary | A community project, not an n8n product; best-effort issue triage on GitHub. | n8n's commercial Support offering does not cover this module, and holding an n8n licence entitles you to nothing here. | README → [Support](../README.md#support) |

This page does not repeat the backend-selection contract for Postgres and
Redis. See the README's [Backing services](../README.md#backing-services)
table for the `postgres_backend` / `redis_backend` split between the
in-cluster defaults this module owns and the `"external"` path, where the
endpoint is the caller's in full.
