# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

# ── Common ────────────────────────────────────────────────────────────────────
# Naming and tagging inputs threaded through every resource this module
# creates, ahead of the product-specific settings below. The analog of the
# friendly_name_prefix/common_tags block HVD modules lead with; ours is named
# and shaped for this module's own resource-naming and tagging needs rather
# than mirroring HVD's variable names, since renaming cluster_name/tags to
# match would be a breaking change with no functional benefit (see #81).

variable "k8s_namespace" {
  description = "Kubernetes namespace to deploy n8n into. Names the namespace the module creates when create_namespace = true (the default), or the existing namespace the module deploys into when create_namespace = false."
  type        = string
  default     = "n8n"

  validation {
    # DNS-1123 label, which is what Kubernetes requires of a namespace name and
    # what every resource this module creates in it inherits. Checked here
    # rather than left to the API server so the failure names the input that
    # caused it, at plan time, instead of surfacing mid-apply.
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.k8s_namespace)) && length(var.k8s_namespace) <= 63
    error_message = "namespace must be a DNS-1123 label, which is what Kubernetes requires of a namespace: 63 characters or fewer, lowercase alphanumerics and hyphens only, starting and ending with an alphanumeric (e.g. \"n8n\", \"n8n-prod\"). Underscores, dots and uppercase are rejected."
  }
}

# ── Core inputs ───────────────────────────────────────────────────────────────
# The hostname n8n is served on, and the namespace it lives in. Everything the
# module needs from outside itself (the cluster, its ingress controller, its
# issuer) reaches it through provider configuration rather than an input; see
# examples/homelab/providers.tf.

variable "n8n_domain" {
  description = "Fully-qualified domain name for n8n (e.g. n8n.example.com). Becomes the Ingress host and the base of the webhook URLs n8n advertises, and must be covered by whatever certificate the named ClusterIssuer issues. The module creates no DNS record for it; see the examples for two worked strategies."
  type        = string

  # One or more labels, each starting and ending alphanumeric with hyphens only
  # inside (so no leading/trailing hyphen and no empty label, which also rules
  # out a doubled dot), then an alphabetic TLD. Length limits are the next
  # block's job. Tightened from a looser single-class regex that accepted
  # "a--b..com" and similar, to match this module's AWS sibling's grammar for
  # the same input.
  validation {
    condition     = can(regex("^([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\\.)+[a-zA-Z]{2,}$", var.n8n_domain))
    error_message = "Value must be a valid fully qualified domain name (e.g. n8n.example.com): dot-separated labels of letters, digits and hyphens, no label starting or ending with a hyphen, ending in an alphabetic TLD."
  }

  # DNS limits, not enforced by the regex above: the Ingress host, n8n's own
  # N8N_HOST/N8N_WEBHOOK_URL, and whatever certificate the ClusterIssuer issues
  # all carry these same limits.
  validation {
    condition = (
      length(var.n8n_domain) <= 253 &&
      alltrue([for label in split(".", var.n8n_domain) : length(label) <= 63])
    )
    error_message = "n8n_domain must be 253 characters or fewer with every dot-separated label 63 characters or fewer, the DNS limits the Ingress host and n8n's own hostname handling both enforce."
  }
}

variable "n8n_additional_domains" {
  description = "Extra fully-qualified hostnames n8n should answer on, beyond n8n_domain. Each becomes an additional host rule on both Ingresses the chart renders (the webhook Ingress derives its hosts from the main one, so the webhook prefixes are routed for every name too) and is added to the single TLS block, so cert-manager issues one Certificate covering all of them. The module creates no DNS records: every name has to resolve to this ingress controller by some means you arrange. It also does not inspect the issued certificate's SAN set, so an issuer that refuses one of the names fails at the Certificate rather than at plan time. n8n_domain stays canonical: it is what n8n advertises as N8N_WEBHOOK_URL and N8N_HOST unless n8n_webhook_url overrides the former. Names are normalized to lowercase, because Kubernetes rejects an uppercase Ingress host and DNS is case-insensitive."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for d in var.n8n_additional_domains : can(regex("^([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\\.)+[a-zA-Z]{2,}$", d))])
    error_message = "Every entry must be a valid fully qualified domain name (e.g. hooks.example.com): dot-separated labels of letters, digits and hyphens, no label starting or ending with a hyphen, ending in an alphabetic TLD."
  }

  validation {
    condition = alltrue([
      for d in var.n8n_additional_domains :
      length(d) <= 253 && alltrue([for label in split(".", d) : length(label) <= 63])
    ])
    error_message = "Every entry must be 253 characters or fewer with every dot-separated label 63 characters or fewer, the same DNS limits n8n_domain enforces."
  }

  validation {
    condition     = !contains(var.n8n_additional_domains, var.n8n_domain)
    error_message = "n8n_domain must not be repeated in n8n_additional_domains; it is always included on the certificate."
  }

  validation {
    condition     = length(distinct(var.n8n_additional_domains)) == length(var.n8n_additional_domains)
    error_message = "n8n_additional_domains must not contain duplicates."
  }

  # The ceiling is inherited from this module's AWS sibling, where ACM's
  # default quota of 10 names per certificate made 9 the most that could be
  # added. Nothing on this platform enforces that number: Let's Encrypt allows
  # 100 names per certificate and cert-manager imposes no limit of its own, so
  # the real constraint is whichever issuer you named in
  # k8s_ingress_cluster_issuer.
  #
  # Kept anyway, as a typo guard rather than a quota. Ten hostnames on one n8n
  # deployment is already unusual, and every name here lands on one Certificate
  # whose issuance is all-or-nothing: a single name whose DNS is wrong fails
  # the whole SAN set, so a long list turns one mistake into a total outage.
  # Raise it deliberately if you genuinely need more.
  validation {
    condition     = length(var.n8n_additional_domains) <= 9
    error_message = "At most 9 additional domains are supported, so 10 hostnames in total. This is a deliberate ceiling rather than a platform limit: Let's Encrypt allows 100 names per certificate. Every name here shares one Certificate, and issuance is all-or-nothing, so one name with wrong DNS fails the whole set."
  }
}

variable "n8n_webhook_url" {
  description = "Public HTTPS base URL used for webhook callbacks (e.g. <https://webhooks.example.com>). Defaults to https://<n8n_domain> when not set. Override when webhooks are served from a different host than the n8n UI."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_webhook_url == null ? true : can(regex("^https://[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.n8n_webhook_url))
    error_message = "n8n_webhook_url must be an https:// base URL with a host and no whitespace (e.g. \"https://webhooks.example.com\"). n8n hands this value to callers as the address to POST to, so a bare hostname, an http:// URL, or a trailing newline produces webhook URLs that external systems cannot reach, with nothing failing on this side."
  }
}

variable "n8n_encryption_key" {
  description = "N8N_ENCRYPTION_KEY value. Leave null (the default) to let the module generate one with random_id (32 bytes, rendered as 64 hex characters). THIS IS NOT A ROTATION MECHANISM. n8n's own docs describe this as the instance's master key, set once at deployment time and never changed; the separate data encryption key stored in the database is what n8n's key-rotation feature actually rotates, unrelated to this input. Setting this to a NEW value against a database that already holds credentials encrypted under a DIFFERENT key does not migrate or re-encrypt anything: n8n reads the new key, the stored credentials were written under the old one, and every one of them becomes permanently unreadable with no recovery path on n8n's side. The only supported uses of a non-null value are (1) the first deployment against a brand-new, empty database, and (2) restoring the EXACT ORIGINAL key into a rebuilt deployment pointed at a database that already holds credentials encrypted under that same key: a rebuilt cluster, or any fresh terraform apply reattaching to existing data. Retrieve that original value beforehand with `terraform output -raw n8n_encryption_key`, or from wherever it was backed up; never invent a new one for an existing database. Must be exactly 64 hexadecimal characters (32 bytes), the shape n8n and the chart expect; anything else is rejected at plan time rather than failing less legibly inside n8n. Leave this null as well when n8n_encryption_key_secret_ref is set instead; setting both is rejected at plan time."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.n8n_encryption_key == null || can(regex("^[0-9a-fA-F]{64}$", var.n8n_encryption_key))
    error_message = "n8n_encryption_key must be exactly 64 hexadecimal characters (32 bytes), the shape random_id.n8n_encryption_key (byte_length = 32) has always produced, or null to let the module generate one."
  }
}

variable "n8n_encryption_key_secret_ref" {
  description = "Existing Kubernetes Secret carrying N8N_ENCRYPTION_KEY, instead of supplying the value through n8n_encryption_key. Different in shape from the other three secret-reference inputs below: the chart's secretRefs.existingSecret (n8n.tf) names a Secret that the chart's n8n.secretEnv helper reads N8N_ENCRYPTION_KEY from by one hardcoded key name, so your Secret only needs to carry that one key. Chart 2.0 no longer reads N8N_HOST, N8N_PORT or N8N_PROTOCOL from it at all (the chart sets N8N_PORT from its own service.port, and the module's editor.url and webhook.url values cover what N8N_HOST and N8N_PROTOCOL used to), so a Secret written for chart 1.x needs no change if it still carries them: the chart simply stops reading those keys. key defaults to \"N8N_ENCRYPTION_KEY\" and exists only for shape parity with the other three secret-reference inputs: the chart hardcodes the key name it reads on this path, so this module rejects any other value at plan time rather than silently ignoring it. Setting this input also gates kubernetes_secret.n8n to zero, since secretRefs.existingSecret replaces that whole Secret rather than one key inside it. The task runner auth token is unaffected: it lives in its own module-managed Secret, kubernetes_secret_v1.n8n_task_runner_token, which taskRunners.authToken.existingSecret points at regardless of this input. Setting this alongside n8n_encryption_key is rejected at plan time. The module does not verify that the referenced Secret exists or carries the required key: a missing key surfaces only as a pod stuck in CreateContainerConfigError, not as a Terraform error."
  type = object({
    name = string
    key  = optional(string)
  })
  default = null

  validation {
    condition     = var.n8n_encryption_key_secret_ref == null || var.n8n_encryption_key == null
    error_message = "Both n8n_encryption_key and n8n_encryption_key_secret_ref are set. Only one may supply the encryption key: remove n8n_encryption_key to consume the referenced Secret, or remove n8n_encryption_key_secret_ref to keep passing the value directly."
  }

  # Written as a nested ternary rather than `== null ||`, per AGENTS.md's
  # consistency rule for guard-style conditions: the null guard gates the
  # `.key` access structurally rather than relying on short-circuit
  # evaluation.
  validation {
    condition     = var.n8n_encryption_key_secret_ref == null ? true : coalesce(var.n8n_encryption_key_secret_ref.key, "N8N_ENCRYPTION_KEY") == "N8N_ENCRYPTION_KEY"
    error_message = "n8n_encryption_key_secret_ref.key must be \"N8N_ENCRYPTION_KEY\" or unset. The chart's n8n.secretEnv helper reads this exact key name from secretRefs.existingSecret and takes no override, unlike the other three secret-reference inputs, whose key the chart does honor."
  }

}

variable "n8n_credentials_overwrite_secret_ref" {
  description = <<-EOT
    Existing Kubernetes Secret containing n8n credential overwrite JSON. The
    module mounts only the selected key, read-only, at
    `/etc/n8n/credentials-overwrite/<key>` on main, worker, and webhook-processor
    pods and sets CREDENTIALS_OVERWRITE_DATA_FILE to that path. name is the
    Secret's name in var.k8s_namespace; key defaults to
    "credentials-overwrite.json". The module accepts only this reference and
    never reads the JSON, so the payload does not enter this module's Helm
    values or managed resources. If Terraform creates the Secret, its payload
    can still enter the caller's state.

    n8n reads the file at startup. Updating the caller-managed Secret does not
    roll pods, and the module cannot add a content checksum without reading
    the payload into state. After each rotation, manually restart the n8n
    main, worker, and webhook-processor Deployments.

    When this input is set, n8n_extra_env may not set
    CREDENTIALS_OVERWRITE_DATA or CREDENTIALS_OVERWRITE_DATA_FILE,
    n8n_extra_volumes may not use the reserved name "credentials-overwrite",
    and n8n_extra_volume_mounts may not use the reserved mount path
    "/etc/n8n/credentials-overwrite". Null (the default) leaves the
    escape-hatch behavior and rendered Helm values unchanged.
  EOT

  type = object({
    name = string
    key  = optional(string, "credentials-overwrite.json")
  })
  default = null

  validation {
    condition = (
      var.n8n_credentials_overwrite_secret_ref == null ? true :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", var.n8n_credentials_overwrite_secret_ref.name))
      && length(var.n8n_credentials_overwrite_secret_ref.name) <= 253
    )
    error_message = "n8n_credentials_overwrite_secret_ref.name must be a DNS-1123 subdomain of 253 characters or fewer, which is what Kubernetes requires of a Secret name: lowercase alphanumerics, hyphens and dots, starting and ending with an alphanumeric, with no empty label (e.g. \"n8n-credentials-overwrite\")."
  }

  validation {
    condition = var.n8n_credentials_overwrite_secret_ref == null ? true : alltrue([
      for label in split(".", var.n8n_credentials_overwrite_secret_ref.name) : length(label) <= 63
    ])
    error_message = "n8n_credentials_overwrite_secret_ref.name must have each dot-separated label 63 characters or fewer, this module's stricter Secret-name label limit."
  }

  validation {
    condition = (
      var.n8n_credentials_overwrite_secret_ref == null ? true :
      can(regex("^[-._a-zA-Z0-9]+$", var.n8n_credentials_overwrite_secret_ref.key))
      && length(var.n8n_credentials_overwrite_secret_ref.key) <= 253
      && !contains([".", ".."], var.n8n_credentials_overwrite_secret_ref.key)
      && !startswith(var.n8n_credentials_overwrite_secret_ref.key, "..")
    )
    error_message = "n8n_credentials_overwrite_secret_ref.key must be a valid Secret key of 253 characters or fewer: alphanumerics, '-', '_' and '.' only, and not \".\", \"..\" or a name starting with \"..\"."
  }

  validation {
    # env.shared is built with merge(), which resolves a duplicate key
    # last-wins, and this input's own CREDENTIALS_OVERWRITE_DATA_FILE entry
    # rides on it, so a caller entry with either name would silently replace
    # the module's.
    condition = var.n8n_credentials_overwrite_secret_ref == null ? true : alltrue([
      for env in var.n8n_extra_env :
      !contains(["CREDENTIALS_OVERWRITE_DATA", "CREDENTIALS_OVERWRITE_DATA_FILE"], env.name)
    ])
    error_message = "n8n_credentials_overwrite_secret_ref conflicts with CREDENTIALS_OVERWRITE_DATA or CREDENTIALS_OVERWRITE_DATA_FILE in n8n_extra_env. Remove the escape-hatch entry and let the dedicated input set the file path."
  }

  validation {
    # Same collision as the n8n_extra_env check just above, but against
    # n8n_extra_env_from_secret: both inputs merge into the same env.shared
    # map, so a caller using the Secret-backed escape hatch instead of the
    # plain one hits the same silent override, and had no guard here at all
    # until this validation was added.
    condition = var.n8n_credentials_overwrite_secret_ref == null ? true : alltrue([
      for env in var.n8n_extra_env_from_secret :
      !contains(["CREDENTIALS_OVERWRITE_DATA", "CREDENTIALS_OVERWRITE_DATA_FILE"], env.name)
    ])
    error_message = "n8n_credentials_overwrite_secret_ref conflicts with CREDENTIALS_OVERWRITE_DATA or CREDENTIALS_OVERWRITE_DATA_FILE in n8n_extra_env_from_secret. Remove the escape-hatch entry and let the dedicated input set the file path."
  }


  validation {
    condition = var.n8n_credentials_overwrite_secret_ref == null ? true : alltrue([
      for volume in var.n8n_extra_volumes : volume.name != "credentials-overwrite"
    ])
    error_message = "n8n_credentials_overwrite_secret_ref reserves the volume name \"credentials-overwrite\". Rename or remove the conflicting n8n_extra_volumes entry."
  }

  validation {
    condition = var.n8n_credentials_overwrite_secret_ref == null ? true : alltrue([
      for mount in var.n8n_extra_volume_mounts : mount.mount_path != "/etc/n8n/credentials-overwrite"
    ])
    error_message = "n8n_credentials_overwrite_secret_ref reserves the mount path \"/etc/n8n/credentials-overwrite\". Move or remove the conflicting n8n_extra_volume_mounts entry."
  }
}

# ── Cluster ───────────────────────────────────────────────────────────────────

variable "create_namespace" {
  description = "When true (the default), the module creates the Kubernetes namespace named by var.k8s_namespace. Set to false to deploy into a namespace that already exists, e.g. one a platform team created with its own resource quotas, labels, or network policies. The module does not validate that the namespace exists; the apply fails on the first resource that references it if it does not. Kept as a static boolean rather than checking for the namespace's existence because count expressions cannot depend on values computed at apply time."
  type        = bool
  default     = true
  nullable    = false
}

variable "create_n8n_workload" {
  description = "When true (the default), the module deploys n8n: the Helm release and everything that belongs to the running application. Set to false for infrastructure-only mode, the counterpart of terraform-aws-n8n's create_kubernetes_resources: the module then provisions only what n8n needs before it can be deployed and a cluster operator (Helm, Argo CD, Flux) installs the chart themselves. In that mode it creates the namespace only when create_namespace is true; CloudNativePG and its readiness Job only when postgres_backend = \"cnpg\", with the optional Pooler gated by cnpg_pooler_enabled and optional CNPG LAN Service gated by cnpg_lan_expose.enabled; and Valkey only when redis_backend = \"valkey\". It keeps module-owned Secrets the n8n release reads, subject to their inputs and caller-owned Secret references. On external backends the password Secrets are yours: n8n-db-secret and n8n-redis-secret are never created in this mode. Skipped: the n8n Helm release (and with it the Ingress, ScaledObject and chart HPA it renders), the webhook supplementary Ingress and HorizontalPodAutoscaler, both PodDisruptionBudgets, the task-runner and binary-data ConfigMaps, the image-pull ServiceAccount, and the metrics LAN Service. Whatever the skipped objects would have contained is exposed by n8n_helm_values, n8n_config_maps and n8n_service_account. With the default (true) the plan is unchanged. Meant for new deployments: setting it to false on a running deployment uninstalls n8n. Rejected in this mode on external backends: a literal db_password (use db_password_secret_ref) and redis_auth_token (use redis_auth_token_secret_ref). See docs/infrastructure-only.md."
  type        = bool
  default     = true
  nullable    = false
}

variable "k8s_namespace_labels" {
  description = "Labels stamped on the namespace the module creates, merged over its own (last write wins). Ignored when create_namespace = false, where the namespace and its labels belong to whoever made it. This is the route to Pod Security Admission: {\"pod-security.kubernetes.io/enforce\" = \"restricted\", \"pod-security.kubernetes.io/enforce-version\" = \"latest\"}. The enforce label has to sit on the namespace, an object the caller could not otherwise reach on the path where this module creates it, so the only route to a PSS-enforced deployment was to stop letting the module create the namespace at all."
  type        = map(string)
  default     = {}
  nullable    = false
}

variable "k8s_namespace_annotations" {
  description = "Annotations stamped on the namespace the module creates. Ignored when create_namespace = false. Separate from k8s_namespace_labels because the two are not interchangeable in Kubernetes: label selectors and admission controllers read labels, while quota tooling, cost allocation and GitOps controllers usually read annotations."
  type        = map(string)
  default     = {}
  nullable    = false
}

variable "n8n_network_policy_enabled" {
  description = "Whether the chart renders its NetworkPolicy over the n8n pods. False by default, matching the chart. Worth understanding before turning on, because it is a port allowlist rather than a segmentation policy: the egress rules the module sends have no destination selector, so each matches every destination and differs only by port, and together they permit DNS, the configured database port, the configured Redis port and 443 to anywhere, and deny every other port to everywhere. Chart 2.0 renders networkPolicy.egress as given and, left empty, allows all egress, so this allowlist is the module's own: the same four rules chart 1.x always wrote. The ingress side is the chart's own default, the release's pods and any source on the service port. What that buys is real but narrow. n8n makes arbitrary outbound HTTP by design, which makes a workflow or an SSRF-prone node a scanner of whatever the pod network can reach, and this closes the part of that surface on non-allowlisted ports: the Talos API on 50000, SMTP, admin panels on 8080. What it does not close is any destination reachable on a port it allows, which includes anything on 443 (the Kubernetes API included) and any host answering on the configured database or Redis port, a LAN Postgres on 5432 included. This is not the input to reach for if you want a destination-scoped allowlist. Kubernetes unions the policies that select a pod and none of them can subtract, so a second, tighter egress policy cannot take back a port this one has already opened to everywhere; turning both on adds that policy's allowances to this one's rather than narrowing anything, so leave this off and write that policy alone. What it will break, if you use them: workflows calling plaintext http:// endpoints on port 80, and an external OpenTelemetry collector on a port outside the allowlist, which is checked at plan time. A same-pod sidecar collector on loopback is not affected and draws no warning, n8n's default of <http://localhost:4318> included, because that traffic never leaves the pod. Requires a CNI that enforces NetworkPolicy; Cilium and Calico do, and a cluster whose CNI ignores it will apply this happily and enforce nothing. The allowlist itself has been exercised live on an enforcing cluster: with the policy on, DNS, the database and Redis ports and 443 all passed, a plain http:// request on port 80 timed out, and the n8n pods reached Ready unaffected. Note also that this input is only half the answer: n8n_extra_helm_values is merged after this module's values, so a `networkPolicy.enabled` set there decides whether the policy is rendered, in either direction, and a `database.port` or `redis.port` set there decides which ports it allows. The plan-time check reads those effective values rather than this module's own."
  type        = bool
  default     = false
  nullable    = false
}

# ── Ingress ───────────────────────────────────────────────────────────────────

variable "create_ingress" {
  description = "Whether the module renders the Ingress for n8n. True (the default) renders one for n8n_domain plus every entry in n8n_additional_domains, using k8s_ingress_class_name and the cert-manager annotations built from k8s_ingress_cluster_issuer. Set false to own routing yourself: the module then creates no Ingress and you build your own from the namespace, n8n_service_name, n8n_webhook_service_name, n8n_service_port and n8n_webhook_path_prefixes outputs. Routing the webhook prefixes to the webhook processors is the part that is easy to get wrong on that path: production webhooks are disabled on the main pods, so a catch-all rule that swallows them returns 404 for every inbound webhook. See examples/homelab-split-ingress."
  type        = bool
  default     = true
}

variable "k8s_ingress_class_name" {
  description = "Ingress class name for the Ingress the chart renders when create_ingress = true. Defaults to \"nginx\" (ingress-nginx)."
  type        = string
  default     = "nginx"
  nullable    = false
}

variable "k8s_ingress_host" {
  description = "Hostname served by the Ingress. Empty string falls back to var.n8n_domain. Only used when create_ingress = true."
  type        = string
  default     = ""
  nullable    = false

  validation {
    # Same FQDN shape n8n_domain enforces, with an escape for the empty
    # string, which is this variable's documented "fall back to n8n_domain"
    # spelling rather than a hostname.
    condition     = var.k8s_ingress_host == "" || can(regex("^([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\\.)+[a-zA-Z]{2,}$", var.k8s_ingress_host))
    error_message = "k8s_ingress_host must be a fully qualified domain name (e.g. editor.example.com), or the empty string to fall back to n8n_domain. It becomes an Ingress host and the webhook fallback address, so a typo here is served rather than caught."
  }
}

variable "k8s_ingress_cluster_issuer" {
  description = "cert-manager ClusterIssuer that issues the TLS certificate for the Ingress. Empty string skips the cert-manager annotation (bring-your-own TLS Secret). Only used when create_ingress = true."
  type        = string
  default     = ""
  nullable    = false
}

variable "k8s_ingress_tls_secret_name" {
  description = "Explicit TLS Secret name for the Ingress. Empty string derives one from the ingress host by replacing dots with dashes and appending -tls. Only used when create_ingress = true."
  type        = string
  default     = ""
  nullable    = false
}

variable "k8s_ingress_extra_annotations" {
  description = "Extra annotations merged onto the Ingress on top of the module's ingress-nginx defaults (last write wins). Only used when create_ingress = true."
  type        = map(string)
  default     = {}
  nullable    = false
}

variable "n8n_proxy_hops" {
  description = "How many proxies append to X-Forwarded-For between the client and an n8n pod, wired to N8N_PROXY_HOPS on every pod type. Where an Ingress is rendered, chart 2.0 computes the variable itself, as 1, on main and the webhook processors, so the module sends this value through chartEnvOverrides there and through env.worker for the workers; without one it goes through env.shared. Either way every pod type carries this input's value. Defaults to 1, which counts a single ingress controller and is right for the Ingress this module renders. Raise it for anything further out: a Cloudflare Tunnel, a CDN, a WAF or an outer reverse proxy each add one, so ingress-nginx behind Cloudflare is 2. A wrong count is as bad as none, and nothing errors either way: too low and n8n reads a proxy's address as the client, too high and it reads a value the client could have forged, and everything keyed on the client address, Express's req.ip, and any rate limit or IP-based restriction built on it, depends on which. n8n writes no per-request source IP to its logs or audit events, so a wrong count never surfaces in n8n's own output; it shows only in whatever downstream consumer trusted the address. Set 0 only if nothing proxies to the pods at all. Rendered whether or not the module owns the Ingress, because a caller running their own routing (create_ingress = false) is behind a proxy just the same; that path previously emitted nothing, so n8n trusted no forwarded header and attributed every request to the ingress controller."
  type        = number
  default     = 1
  nullable    = false

  validation {
    condition     = var.n8n_proxy_hops == floor(var.n8n_proxy_hops) && var.n8n_proxy_hops >= 0 && var.n8n_proxy_hops <= 10
    error_message = "n8n_proxy_hops must be a whole number between 0 and 10. It counts proxies in front of the pods, so a fraction is not a hop, and a value past 10 is a typo rather than a topology: each hop tells n8n to trust one more entry in a header the client controls."
  }
}

variable "n8n_payload_size_max" {
  description = "Largest request body n8n accepts, in MiB, wired to N8N_PAYLOAD_SIZE_MAX on every pod type. Null (the default) omits the env var so n8n's own default (16 MiB) applies, and the Ingress proxy-body-size annotation stays at its own literal (32m). Setting this derives the annotation from the same value (plus 2 MiB of multipart-framing headroom) so the proxy's limit and n8n's limit cannot disagree: left at the two independent defaults, a payload between 16 MiB and 32m clears nginx only to be rejected inside n8n with an error that points at the application instead of the front door. Raise it for workflows that receive large webhook payloads; the oversized request is then refused at the proxy with a 413 that names the limit instead. See the ingress_proxy_body_size output for create_ingress = false callers."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_payload_size_max == null ? true : (var.n8n_payload_size_max == floor(var.n8n_payload_size_max) && var.n8n_payload_size_max >= 1)
    error_message = "n8n_payload_size_max must be a whole number of MiB of at least 1, or null to leave n8n's default (16 MiB) and the Ingress annotation's own literal (32m) in place. It sizes both n8n's body limit and the Ingress annotation derived from it."
  }
}

variable "n8n_extra_helm_values" {
  description = "Raw YAML merged on top of the module-rendered chart values. The escape hatch for chart knobs this module exposes no typed input for. Merging is Helm's, which coalesces maps but replaces lists outright, so an overlay that sets a list the module already renders substitutes its own rather than adding to it. The environment is not one of those lists on chart 2.x: the module sends it as the env.shared, env.worker and env.taskRunner maps, so an overlay can add or change a single variable under env.shared, env.worker or env.taskRunner without replacing the rest, and Helm lets the overlay's value win over the module's. A name the chart computes from its own values (N8N_PORT and the DB_, QUEUE_ and EXECUTIONS_ families, and so on) fails the Helm render when an env map sets it, so set the chart value instead, or put the name in chartEnvOverrides for a deliberate replacement. config.extraEnv and the chart's other pre-2.0 extraEnv lists were retired in chart 2.0, and an overlay naming one fails the render. The module owns queueMode.enabled and taskRunners.enabled; use n8n_task_runners_enabled to control runners. n8n_extra_env and n8n_extra_env_from_secret are the typed inputs for caller environment."
  type        = string
  default     = ""
  nullable    = false

  validation {
    # config.extraEnv is one of the env lists chart 2.0 retired: the render
    # fails on it outright (n8n.retiredKeys), so a caller who kept an overlay
    # written for chart 1.x finds out at the apply, after the plan said yes.
    # Refusing it here moves that to plan time and names the replacement.
    #
    # Only this one key is refused. The chart's other retired env lists fail
    # the same way at apply with the chart's own message, and everything else
    # the overlay can reach is still the escape hatch it is meant to be.
    condition = try(
      !contains(keys(try(yamldecode(var.n8n_extra_helm_values).config, {})), "extraEnv"),
      true
    )
    error_message = "n8n_extra_helm_values must not set config.extraEnv. Chart 2.0 retired that list and fails the Helm render on it. Set plain variables with n8n_extra_env and secretKeyRef ones with n8n_extra_env_from_secret, or overlay a single variable under env.shared."
  }

  validation {
    # These settings define the pod topology the capacity model accounts for.
    # queue mode is always on; runner enablement has a typed module input.
    condition = (
      !contains(try(keys(try(yamldecode(var.n8n_extra_helm_values).queueMode, {})), []), "enabled") &&
      !contains(try(keys(try(yamldecode(var.n8n_extra_helm_values).taskRunners, {})), []), "enabled")
    )
    error_message = "n8n_extra_helm_values must not set queueMode.enabled or taskRunners.enabled. The module always enables queue mode and exposes runner control through n8n_task_runners_enabled, keeping pod topology and capacity accounting aligned."
  }
  validation {
    condition = length(var.n8n_image_pull_secrets) == 0 ? true : (
      can(keys(try(yamldecode(var.n8n_extra_helm_values).serviceAccount, {}))) &&
      !contains(try(keys(try(yamldecode(var.n8n_extra_helm_values).serviceAccount, {})), []), "name") &&
      !contains(try(keys(try(yamldecode(var.n8n_extra_helm_values).serviceAccount, {})), []), "create")
    )
    error_message = "When n8n_image_pull_secrets is non-empty, n8n_extra_helm_values must keep serviceAccount as a map and must not set serviceAccount.name or serviceAccount.create; the module-managed ServiceAccount output must match the chart."
  }

  validation {
    condition = can(keys(try(yamldecode(var.n8n_extra_helm_values).image, {}))) ? (
      !contains(
        try(keys(try(yamldecode(var.n8n_extra_helm_values).image, {})), []),
        "tag"
      )
    ) : false
    error_message = "n8n_extra_helm_values must not set image.tag; use n8n_image_tag so the module can enforce the n8n 3.x requirement."
  }

  validation {
    condition = var.n8n_task_runners_enabled ? (
      can(keys(try(yamldecode(var.n8n_extra_helm_values).taskRunners, {}))) &&
      !contains(
        try(keys(try(yamldecode(var.n8n_extra_helm_values).taskRunners, {})), []),
        "customConfig"
      )
    ) : true
    error_message = "When n8n_task_runners_enabled is true, n8n_extra_helm_values must keep taskRunners as a map and must not set taskRunners.customConfig; the module-managed ConfigMap output must match the chart."
  }

  validation {
    condition = var.n8n_binary_data_mode == "filesystem" ? (
      can(keys(try(yamldecode(var.n8n_extra_helm_values).env, {}))) &&
      alltrue([
        for scope in ["shared", "worker"] : try(length(setintersection(
          keys(try(yamldecode(var.n8n_extra_helm_values).env[scope], {})),
          ["N8N_DEFAULT_BINARY_DATA_MODE", "N8N_STORAGE_PATH"]
        )) == 0, false)
      ])
    ) : true
    error_message = "When n8n_binary_data_mode is filesystem, n8n_extra_helm_values must keep env, env.shared and env.worker as maps, and must not set N8N_DEFAULT_BINARY_DATA_MODE or N8N_STORAGE_PATH there; the module-managed ConfigMap reference and shared storage path must match the chart."
  }
}

# Cluster-wide operators (an ingress controller, cert-manager, CloudNativePG,
# KEDA, metrics-server) are the caller's to install; see AGENTS.md for why the
# module owns none of them. Where an input attests to one being present,
# Terraform cannot see whether it actually is at plan time, so the claim is the
# caller's alone and getting it wrong surfaces after the apply rather than
# during it. See each variable for what actually breaks and how.

# ── Chart repositories ────────────────────────────────────────────────────────
# Each helm_release's repository argument, exposed so any of the five charts
# can be pulled from a private mirror instead of its public upstream. Every
# default reproduces the module's own hardcoded value exactly, so leaving all
# five unset is a no-op for every existing deployment. This is the other half
# of air-gapped support: n8n_image_repository already lets the n8n container
# image itself be mirrored, but until these existed the five charts had no
# such input, so a cluster with no egress to their public repositories could
# not come up regardless of what the image pointed at.
#
# A mirror must carry the exact version each chart is pinned to in "Chart
# versions" below, since all five versions are now explicit. Mirroring a
# subset of upstream's versions is the common case, so expect to set the
# matching *_chart_version alongside the repository rather than only the
# repository.

variable "n8n_chart_repository" {
  description = "Helm chart repository for the n8n chart. Defaults to the public upstream (oci://ghcr.io/n8n-io/n8n-helm-chart). Point this at a private mirror, e.g. a Harbor or Zot OCI registry inside the network, for a cluster with no egress to ghcr.io. The mirror must serve the exact chart version named by n8n_chart_version, byte for byte as upstream published it; this module does not verify that a mirrored repository actually carries it, and it decides chart-version-dependent behavior (such as which pod env entries the chart already renders) from n8n_chart_version alone, never from this repository's address."
  type        = string
  default     = "oci://ghcr.io/n8n-io/n8n-helm-chart"

  validation {
    condition     = can(regex("^(https://|oci://)[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.n8n_chart_repository)) && !endswith(var.n8n_chart_repository, "/")
    error_message = "n8n_chart_repository must be a URL starting with https:// or oci://, with a host, no whitespace and no trailing slash. The module appends /n8n to an OCI repository itself, so a trailing slash renders a double-slash chart reference the registry rejects at apply."
  }
}

variable "valkey_chart_repository" {
  description = "Helm chart repository for the Valkey chart. Defaults to the public upstream (<https://valkey-io.github.io/valkey-helm>). Only used when redis_backend = \"valkey\"."
  type        = string
  default     = "https://valkey-io.github.io/valkey-helm"

  validation {
    condition     = can(regex("^(https://|oci://)[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.valkey_chart_repository)) && !endswith(var.valkey_chart_repository, "/")
    error_message = "valkey_chart_repository must be a URL starting with https:// or oci://, with a host, no whitespace and no trailing slash, the same rule n8n_chart_repository enforces."
  }
}

# ── Chart versions ────────────────────────────────────────────────────────────
# The four controller charts alongside n8n's own. n8n_chart_version has always
# been pinned; these four were not passed a `version` at all, which meant the
# installed version was whatever each repository's index happened to serve at
# the moment of the first apply. Two deployments of the same module commit
# could therefore be running different controller versions, and neither the
# plan nor the state made that visible until something broke.
#
# Every default is the version the public repository serves as latest as of
# 2026-08-05, so a fresh apply installs exactly what it would have installed
# unpinned. A deployment that first applied earlier and is still on an older
# chart plans an in-place Helm upgrade to the pinned version on its next apply.
# That is the intended cost: a deliberate, reviewable upgrade in a plan beats a
# version nobody chose. Override any of these to stay where you are.
#
# Bumping a default here is a module change worth its own CHANGELOG entry,
# because it upgrades a cluster-scoped controller for every consumer who has
# not pinned. See AGENTS.md → "When adding a new input".

variable "n8n_chart_version" {
  description = "n8n Helm chart version to deploy. Must be an exact version, not a constraint: the Helm provider resolves this literally. The module requires chart 2.x: it passes n8n's environment through the chart 2.0 env.shared, env.worker and env.taskRunner maps, which a chart 1.x does not read. Chart 2.0 also runs n8n 3.x, so moving an existing deployment onto it is a one-way n8n 3.0 database migration: back up the database and the encryption key first and read docs/upgrading-n8n.md."
  type        = string
  default     = "2.0.0"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$", var.n8n_chart_version))
    error_message = "n8n_chart_version must be an exact SemVer 2 version such as \"2.0.0\" or \"2.1.0-rc.1\". Helm resolves chart versions literally here, so a range (\">= 2.0\", \"~2.0.0\"), a leading \"v\", or a floating tag is not accepted."
  }

  validation {
    # Guarded by the SemVer-format validation above: an unparsable version
    # already failed that one, so this one stays silent on it rather than
    # crashing on tonumber() below. The major component sits before the first
    # dot regardless of any "-prerelease" or "+build" suffix, so no stripping
    # is needed to read it.
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$", var.n8n_chart_version)) ? tonumber(split(".", var.n8n_chart_version)[0]) >= 2 : true
    error_message = "n8n_chart_version must be chart major 2 or higher. The module passes n8n's environment through chart 2.0's env.shared and env.worker maps (see helm_release.n8n), which a chart 1.x does not read: it renders its own pre-2.0 config.extraEnv list instead, so n8n would start with no database, Redis, encryption key, or any other configuration at all."
  }

  validation {
    # The chart 2.0.0 release candidates do not take the values this module
    # sends for 2.0.0: both ship an n8n 2.x appVersion (rc.1 is 2.44.5, rc.2 is
    # 2.47.4) whose main process cannot start under 2.0.0's task runner
    # settings. Later release candidates are not covered by this rule.
    condition     = !can(regex("^2\\.0\\.0-rc\\.", var.n8n_chart_version))
    error_message = "n8n_chart_version 2.0.0-rc.N is a release candidate that this module does not support: the module's values target the stable 2.0.0, and both candidates ship an n8n 2.x application whose main process cannot start under it. Use \"2.0.0\" or later."
  }
}

variable "n8n_image_tag" {
  description = "n8n application image tag to deploy. Defaults to a concrete published version, which the module bumps deliberately with a CHANGELOG entry, on the same policy as the chart version pins above: 3.4.1, the appVersion of the pinned chart 2.0.0. Chart 2.x needs n8n 3.x, so a tag that reads as a version below 3.0 fails the plan (a precondition on helm_release.n8n): an n8n 2.x main stops at startup under the chart's task runner settings. n8n 3.0 changes the database on its first start and n8n 2.x cannot run against it afterwards, so moving an existing deployment onto it is one-way: back up the database and the encryption key first (see docs/upgrading-n8n.md). Set it to null to hand the decision back to the chart, whose own default resolves to the pinned chart's appVersion (the n8n version that chart release was built and tested against) rather than to a floating tag; an upgrade of n8n_chart_version alone, with this input left null, then silently moves the running n8n version along with it, and nothing about that is visible in a plan, which is why the module pins rather than defers. Pin a different 3.x version here to upgrade on your own schedule; see docs/upgrading-n8n.md for the order that upgrade has to follow, and <https://docs.n8n.io/changelog/v30-breaking-changes/> for the n8n 3.0 breaking changes."
  type        = string
  default     = "3.4.1"

  validation {
    condition     = var.n8n_image_tag == null ? true : can(regex("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$", var.n8n_image_tag))
    error_message = "n8n_image_tag must be a non-empty string with no whitespace, containing only alphanumeric characters, dots, underscores, and hyphens (e.g. \"1.2.3\", \"1.2.3-alpine\"). Set to null to use the chart's default (its own appVersion)."
  }
}

variable "n8n_image_repository" {
  description = "Container image repository for the n8n application, without a tag (e.g. \"registry.example.com/n8n\"). When it is null (the default), the Helm chart's own repository applies (currently `docker.n8n.io/n8nio/n8n`). Point this at a custom image built from the n8n base image to bake community packages into the image itself, which removes the boot-time npm install that n8n_reinstall_missing_packages performs on every pod start. Set the tag through n8n_image_tag, not here. Two things come with a custom image: the image has to be pullable from the cluster, so a private registry needs its credentials listed in n8n_image_pull_secrets unless your nodes are already authenticated to it; and when the tag is not a published n8n version, also set n8n_task_runner_image_tag, because the chart derives the task runner sidecar's tag from this image's tag."
  type        = string
  default     = null

  validation {
    # Grammar and its rationale: local.image_repository_regex (locals.tf).
    condition     = var.n8n_image_repository == null ? true : can(regex(local.image_repository_regex, var.n8n_image_repository))
    error_message = "n8n_image_repository must be a bare image repository reference that Docker can pull: an optional registry host with an optional port, then one or more lowercase path components (e.g. \"myregistry.example.com/n8n\", \"registry.internal:5000/n8n\", \"n8nio/n8n\", \"[2001:db8::1]:5000/n8n\"). No scheme (\"https://\"), no whitespace, no uppercase path components, and no empty label anywhere, which rules out a trailing slash, a doubled slash, and a doubled dot. Set to null to use the chart's default (docker.n8n.io/n8nio/n8n)."
  }

  validation {
    # The chart renders `image: "{{ .Values.image.repository }}:{{ .Values.image.tag }}"`,
    # so a tag or digest carried in the repository string would render an
    # unpullable reference like "myrepo/n8n:1.2.3:stable". Catch it at plan time
    # and point at the right input instead of failing at pod start.
    condition     = var.n8n_image_repository == null ? true : !can(regex(":", reverse(split("/", var.n8n_image_repository))[0]))
    error_message = "n8n_image_repository must not include a tag or digest, because the chart appends the tag itself. Pass the version via n8n_image_tag instead (e.g. n8n_image_repository = \"myregistry.example.com/n8n\", n8n_image_tag = \"2.27.4\")."
  }

  validation {
    # Docker limits the repository path to 255 characters, measured after it
    # normalizes the reference (distribution/reference v0.6.0, Parse and
    # splitDockerDomain), not the whole string. The registry host is removed
    # when the first component looks like one (localhost, or it contains a dot,
    # a colon or an uppercase letter), and a single-component Docker Hub name
    # gains a "library/" prefix. So "registry.example.com/" plus 255 characters
    # is pullable, while a bare 248-character name is not.
    #
    # The host-stripping pattern excludes "_" on purpose. A host label cannot
    # contain one but a path component can, so for "a_b.c/..." Docker first
    # picks "a_b.c" as the host, then Parse fails to match it as one and counts
    # the whole string as the path. "(?s)" keeps a value containing a newline on
    # the grammar validation's message instead of a regex error.
    condition = var.n8n_image_repository == null ? true : length(join("", [
      can(regex("^(?:(?:docker\\.io|index\\.docker\\.io)/)?[^/]+$", var.n8n_image_repository)) ? "library/" : "",
      can(regex("^(?:localhost|[^/_]*[.:A-Z][^/_]*)/", var.n8n_image_repository)) ? regex("(?s)^[^/]+/(.*)$", var.n8n_image_repository)[0] : var.n8n_image_repository,
    ])) <= 255
    error_message = "n8n_image_repository's repository path must be 255 characters or fewer, Docker's limit. The path is measured without the registry host, and a single-component Docker Hub name counts its implicit \"library/\" prefix."
  }
}

variable "n8n_image_pull_secrets" {
  description = "Names of existing Kubernetes secrets of type kubernetes.io/dockerconfigjson, in var.k8s_namespace, that the n8n pods authenticate to their image registry with. Leave empty (the default) for a public registry, or where the nodes themselves are already authenticated to the registry through the kubelet's credential provider. Setting this changes who owns the ServiceAccount: the module creates the account itself, attaches these secrets to it, and passes serviceAccount.create = false, an arrangement the chart documents and supports, rather than passing the names to the chart's own top-level imagePullSecrets value (new in chart 2.0, which renders it onto every pod spec). The module's account takes a different name from the chart's, so that turning this on for a deployment that already exists does not collide with the account Helm still owns. Creating and rotating the secrets stays the caller's job, because a dockerconfigjson generated here would sit in plaintext in Terraform state; kubectl create secret docker-registry, or an operator like External Secrets, are the usual routes. This is also the wrong tool for a registry whose authorization tokens expire on a schedule: prefer node-level authentication, or a controller that refreshes the Secret, over a value Terraform would have to re-apply."
  type        = list(string)
  default     = []

  validation {
    # A secret name is a DNS-1123 subdomain. Rejecting a malformed one here
    # beats the alternative: the ServiceAccount apply fails partway through,
    # after the cluster and the namespace already exist.
    condition = alltrue([
      for name in var.n8n_image_pull_secrets :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", name))
    ])
    error_message = "Every n8n_image_pull_secrets entry must be a DNS-1123 subdomain, which is what Kubernetes requires of a secret name: lowercase alphanumerics, hyphens and dots, starting and ending with an alphanumeric, with no empty label (e.g. \"ecr-cross-account\"). Pass the secret's name, not its contents."
  }

  validation {
    condition = alltrue([
      for name in var.n8n_image_pull_secrets : length(name) <= 253
    ])
    error_message = "Every n8n_image_pull_secrets entry must be 253 characters or fewer, the Kubernetes limit on a secret name."
  }

  validation {
    condition = alltrue([
      for name in var.n8n_image_pull_secrets :
      alltrue([for label in split(".", name) : length(label) <= 63])
    ])
    error_message = "Every n8n_image_pull_secrets entry must have each dot-separated label 63 characters or fewer, this module's stricter Secret-name label limit."
  }

  validation {
    # Kubernetes tolerates a repeated imagePullSecrets entry, but a duplicate
    # here is far more likely to be a copy-paste slip than an intent.
    condition     = length(distinct(var.n8n_image_pull_secrets)) == length(var.n8n_image_pull_secrets)
    error_message = "n8n_image_pull_secrets must not repeat a secret name. Listing one twice adds nothing, since the kubelet tries each entry once."
  }
}

variable "n8n_helm_timeout" {
  description = "Seconds Terraform waits for the n8n Helm release to converge. Increase for large deployments where rolling out 50+ pods (workers + webhook processors + main) exceeds the default. 600s is fine for the default/medium examples; large deployments at 250+ pods need ~1800s."
  type        = number
  default     = 600

  validation {
    condition     = var.n8n_helm_timeout == floor(var.n8n_helm_timeout) && var.n8n_helm_timeout >= 60
    error_message = "n8n_helm_timeout must be a whole number of at least 60 seconds. The Helm provider types the timeout as an integer, so a fraction fails at apply after the plan has said yes."
  }
}

variable "n8n_helm_atomic" {
  description = "Whether a failed n8n Helm install or upgrade rolls itself back. Sets atomic on the n8n helm_release; cleanup_on_fail is always false. Defaults to false, consistent with the n8n chart's upgrade guide, which rolls back by hand after a database restore: a failed upgrade fails the apply and leaves the release as it is, for you to inspect and then fix forward or roll back by hand (see docs/upgrading-n8n.md#rolling-back). An automatic rollback restores the previous Kubernetes objects but never the database, so once a newer n8n has migrated it, rolling back can start the older n8n against a schema it cannot run on (n8n 3.0's first start is one such one-way migration). Set to true to have Helm roll back any upgrade, or uninstall any first install, that does not become ready within n8n_helm_timeout. With false, a failed first install is not saved to Terraform state on hashicorp/helm 3.3.0, so the next apply fails with \"cannot re-use a name that is still in use\"; see docs/troubleshooting.md. true is safe for a first install onto a new database (postgres_backend = \"cnpg\"), where there is no older n8n or data to protect. With postgres_backend = \"external\" and an existing database, Helm still removes only Kubernetes objects: it does not undo anything n8n already migrated or wrote, so keep a database backup. cleanup_on_fail stays false either way: Helm runs it before any rollback and it deletes the objects the failed revision created, which the updated Deployments already reference."
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_timezone" {
  description = "Timezone for n8n (e.g. UTC, America/New_York, Europe/London). Drives two env vars that are not the same setting once this is set away from \"UTC\": TZ (rendered by the chart from config.timezone, the process clock and log timestamps) and GENERIC_TIMEZONE (emitted by the module only when this differs from \"UTC\", the timezone Schedule Triggers actually fire in, whose n8n default is America/New_York). The chart renders only TZ, so a non-UTC value here without the module's own GENERIC_TIMEZONE emission would leave schedules firing on US Eastern regardless, while the logs looked correct; leaving this at the default \"UTC\" renders exactly as before. Must be an IANA zone name: n8n passes it to the JavaScript runtime, which falls back to the container's own zone (UTC) for a name it does not recognise, so a typo changes every schedule trigger's firing time without erroring."
  type        = string
  default     = "UTC"
  nullable    = false

  validation {
    # Shape only. The IANA database is not readable from Terraform, so this
    # catches the malformed value ("", "GMT+2", "New York") and not the merely
    # wrong one ("America/New_Yrok"). Three segments because zones like
    # America/Argentina/Buenos_Aires exist; + and - because Etc/GMT+5 is legal.
    condition     = can(regex("^[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+){0,2}$", var.n8n_timezone))
    error_message = "n8n_timezone must be an IANA timezone name such as \"UTC\", \"Europe/London\" or \"America/Argentina/Buenos_Aires\". Spaces and an empty string are not accepted. This checks the shape only; a well-formed name that is not in the timezone database is silently ignored by n8n and falls back to UTC."
  }
}

variable "n8n_log_level" {
  description = "n8n log level. Maps to the N8N_LOG_LEVEL environment variable. One of: silent, error, warn, info, debug, verbose."
  type        = string
  default     = "info"

  validation {
    condition     = contains(["silent", "error", "warn", "info", "debug", "verbose"], var.n8n_log_level)
    error_message = "n8n_log_level must be one of: silent, error, warn, info, debug, verbose."
  }
}

variable "n8n_log_output" {
  description = "n8n log output destination(s). Maps to the N8N_LOG_OUTPUT environment variable. Comma-separated subset of: console, file (e.g. \"console\", \"file\", \"console,file\"). Note: this variable does NOT control log *format*: setting an invalid value (e.g. \"json\") leaves Winston with no transport and silently drops all logs. To emit JSON-formatted logs, configure n8n's logging block separately; this env var only selects destinations."
  type        = string
  default     = "console"

  validation {
    condition     = alltrue([for v in split(",", var.n8n_log_output) : contains(["console", "file"], trimspace(v))])
    error_message = "n8n_log_output only accepts console and/or file (comma-separated, e.g. \"console\" or \"console,file\")."
  }
}

variable "n8n_smtp" {
  description = "SMTP server n8n sends user-management email through: invites, password resets, workflow-shared notifications. Null (the default) configures no mail and those emails are silently not sent, which is n8n's own behavior with no SMTP host set; the invite flow still works via copyable invite links. Set host and sender to enable it. port defaults to 465 and ssl to true (implicit TLS); for a STARTTLS server use port 587 with ssl = false, and starttls (true by default) then upgrades the connection. user is optional for unauthenticated relays. The password never passes through this input: password_secret_ref names a Secret and key (key defaults to \"password\") that must already exist in the release namespace, read by the pods as a secretKeyRef, so the value never lands in Terraform state or the Helm release values."
  type = object({
    host     = string
    sender   = string
    port     = optional(number, 465)
    ssl      = optional(bool, true)
    starttls = optional(bool, true)
    user     = optional(string)
    password_secret_ref = optional(object({
      name = string
      key  = optional(string)
    }))
  })
  default = null

  validation {
    condition     = var.n8n_smtp == null ? true : length(var.n8n_smtp.host) > 0
    error_message = "n8n_smtp.host must be a non-empty hostname when n8n_smtp is set."
  }

  validation {
    condition     = var.n8n_smtp == null ? true : length(var.n8n_smtp.sender) > 0
    error_message = "n8n_smtp.sender must be a non-empty address when n8n_smtp is set."
  }
}

variable "n8n_diagnostics_enabled" {
  description = "Whether n8n sends anonymous diagnostics and telemetry to n8n's own endpoints (telemetry.n8n.io and PostHog). Maps to N8N_DIAGNOSTICS_ENABLED. Null (the default) omits the env var and n8n's own default applies, which is true: a self-hosted instance phones home unless told otherwise. Set false for the telemetry off switch, which is the usual reason this input exists; set true to pin the current behavior against a future n8n default change."
  type        = bool
  default     = null
}

variable "valkey_chart_version" {
  description = "Version of the valkey-io/valkey-helm chart to install. Only used when redis_backend = \"valkey\". 1.0.0 and later require Valkey 9.0 or later (image.tag); this module leaves image.tag unset, so the chart's own default applies."
  type        = string
  default     = "1.0.0"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$", var.valkey_chart_version))
    error_message = "valkey_chart_version must be an exact SemVer 2 version such as \"1.0.0\", the same rule n8n_chart_version enforces. Helm resolves chart versions literally here, so a range or a leading \"v\" is not accepted."
  }

  validation {
    # helm_release.valkey (redis_valkey.tf) renders persistence/extraConfig,
    # the 1.0.0 key shapes; it does not branch on the version pinned here. A
    # 0.x chart requires dataStorage/valkeyConfig instead and refuses the
    # 1.0.0 shape outright, so pinning below 1.0.0 would silently stop
    # persistence and append-only settings from reaching the chart rather
    # than failing loudly. Rejected at plan time instead: bump the pin to
    # 1.0.0 or later. There is no escape hatch to render the 0.x shape; open
    # an issue if you need one.
    condition     = can(regex("^([0-9]+)\\.", var.valkey_chart_version)) ? tonumber(regex("^([0-9]+)\\.", var.valkey_chart_version)[0]) >= 1 : true
    error_message = "valkey_chart_version must be 1.0.0 or later: redis_valkey.tf renders the 1.0.0 values shape (persistence/extraConfig), which a 0.x chart refuses to render, silently dropping valkey_storage_size/valkey_storage_class/valkey_append_only_enabled instead of failing the apply."
  }
}

# ── n8n resource requests and limits ──────────────────────────────────────────

variable "n8n_main_cpu_request" {
  description = "CPU request for n8n main pods (e.g. 1000m, 500m)"
  type        = string
  default     = "1000m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_main_cpu_request))
    error_message = "n8n_main_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_main_cpu_limit" {
  description = "CPU limit for n8n main pods (e.g. 2000m, 1000m)"
  type        = string
  default     = "2000m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_main_cpu_limit))
    error_message = "n8n_main_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_main_memory_request" {
  description = "Memory request for n8n main pods (e.g. 2Gi, 1Gi)"
  type        = string
  default     = "2Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_main_memory_request))
    error_message = "n8n_main_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_main_memory_limit" {
  description = "Memory limit for n8n main pods (e.g. 4Gi, 2Gi)"
  type        = string
  default     = "4Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_main_memory_limit))
    error_message = "n8n_main_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_worker_cpu_request" {
  description = "CPU request for n8n worker pods (e.g. 500m, 1000m)"
  type        = string
  default     = "500m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_worker_cpu_request))
    error_message = "n8n_worker_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_worker_cpu_limit" {
  description = "CPU limit for n8n worker pods (e.g. 1000m, 2000m)"
  type        = string
  default     = "1000m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_worker_cpu_limit))
    error_message = "n8n_worker_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_worker_memory_request" {
  description = "Memory request for n8n worker pods (e.g. 1Gi, 2Gi)"
  type        = string
  default     = "1Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_worker_memory_request))
    error_message = "n8n_worker_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_worker_memory_limit" {
  description = "Memory limit for n8n worker pods (e.g. 2Gi, 4Gi)"
  type        = string
  default     = "2Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_worker_memory_limit))
    error_message = "n8n_worker_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_webhook_cpu_request" {
  description = "CPU request for n8n webhook processor pods (e.g. 300m, 500m). This default is sized for typical webhook traffic, not for n8n_reinstall_missing_packages = true: a low request against an npm-install CPU spike is what drives the CPU-based HPA into a scale-up-on-every-rollout loop. Raise to at least 800m when that toggle is on; see n8n_reinstall_missing_packages and docs/troubleshooting.md."
  type        = string
  default     = "300m"
  # nullable = false on this and the three quantity variables below because
  # check.webhook_resources_sized_for_reinstall_missing_packages interpolates
  # all four in its error_message, and Terraform evaluates that message
  # alongside the condition, not lazily on failure. Without it, an explicit
  # null propagates into the interpolation and aborts the plan from inside a
  # block whose entire purpose is to warn without failing; with it, Terraform
  # substitutes the default at the variable boundary.
  nullable = false

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_webhook_cpu_request))
    error_message = "n8n_webhook_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_webhook_cpu_limit" {
  description = "CPU limit for n8n webhook processor pods (e.g. 800m, 1000m). Raise to at least 1500m when n8n_reinstall_missing_packages = true; see that variable and docs/troubleshooting.md."
  type        = string
  default     = "800m"
  # See n8n_webhook_cpu_request for why the four quantity variables carry this.
  nullable = false

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_webhook_cpu_limit))
    error_message = "n8n_webhook_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_webhook_memory_request" {
  description = "Memory request for n8n webhook processor pods (e.g. 512Mi, 1Gi). Raise to at least 1Gi when n8n_reinstall_missing_packages = true; see that variable and docs/troubleshooting.md."
  type        = string
  default     = "512Mi"
  # See n8n_webhook_cpu_request for why the four quantity variables carry this.
  nullable = false

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_webhook_memory_request))
    error_message = "n8n_webhook_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_webhook_memory_limit" {
  description = "Memory limit for n8n webhook processor pods (e.g. 1Gi, 2Gi). This default is too low for n8n_reinstall_missing_packages = true: concurrent npm installs plus the n8n baseline can exceed it and OOMKill the pod mid-install into a reinstall/broadcast crash loop. Raise to at least 2Gi when that toggle is on; see that variable and docs/troubleshooting.md."
  type        = string
  default     = "1Gi"
  # See n8n_webhook_cpu_request for why the four quantity variables carry this.
  nullable = false

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_webhook_memory_limit))
    error_message = "n8n_webhook_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_node_max_old_space_size_mb" {
  description = <<-EOT
    V8 old-space heap ceiling in MB, emitted as
    `NODE_OPTIONS=--max-old-space-size=<value>` on every n8n container (main,
    worker, and webhook processor; the chart has no per-tier env path).
    Defaults to null: no NODE_OPTIONS is set and V8 sizes the heap itself, at
    roughly half the container memory limit up to a fixed cap of about 2 GiB.

    Size it against the SMALLEST of n8n_main_memory_limit,
    n8n_worker_memory_limit and n8n_webhook_memory_limit, leaving roughly 25%
    of that limit for non-heap memory (buffers, stacks, binary data in
    flight). Example: limits of 4Gi across the board support a value around
    3072.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.n8n_node_max_old_space_size_mb == null ? true : var.n8n_node_max_old_space_size_mb >= 256
    error_message = "n8n_node_max_old_space_size_mb must be at least 256 (MB), or null to leave V8's own default in place."
  }

  # Rejected rather than truncated: --max-old-space-size takes an integer, and
  # Node parses a fractional value by discarding everything from the decimal
  # point on. 3072.9 would silently become 3072 and 0.5 would become 0, which
  # is a heap ceiling of zero on every pod.
  validation {
    condition     = var.n8n_node_max_old_space_size_mb == null ? true : floor(var.n8n_node_max_old_space_size_mb) == var.n8n_node_max_old_space_size_mb
    error_message = "n8n_node_max_old_space_size_mb must be a whole number of MB. Node truncates a fractional --max-old-space-size at the decimal point rather than rounding it."
  }
}

# ── Execution settings ────────────────────────────────────────────────────────

variable "n8n_worker_concurrency" {
  description = "Number of jobs each worker pod can process simultaneously, passed to n8n as the --concurrency flag via queueMode.workerConcurrency. Null (the default) omits the flag entirely, matching the chart's own default for queueMode.workerConcurrency (empty), so n8n falls back to its own default of 10. n8n takes a worker's concurrency from n8n_execution_concurrency_limit (N8N_CONCURRENCY_PRODUCTION_LIMIT) instead of this flag, and ignores this flag entirely, whenever that limit is set to anything other than -1; chart 2.0 fails the Helm render outright if both are set at once in queue mode, which this module always runs in. See n8n_execution_concurrency_limit's validation, which enforces that the two cannot both be set."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_worker_concurrency == null ? true : var.n8n_worker_concurrency >= 1
    error_message = "Worker concurrency must be at least 1, or null to use n8n's own default (10)."
  }
}

variable "n8n_execution_timeout" {
  description = "Default execution timeout in seconds (-1 to disable). The chart emits no env var at -1, which is n8n's own spelling for no limit."
  type        = number
  default     = 7200
  nullable    = false

  validation {
    condition     = var.n8n_execution_timeout == floor(var.n8n_execution_timeout) && (var.n8n_execution_timeout == -1 || var.n8n_execution_timeout > 0)
    error_message = "n8n_execution_timeout must be a whole number of seconds greater than 0, or exactly -1 to disable the timeout. 0 and negative values other than -1 are not a shorter timeout, they are a value n8n does not define."
  }
}

variable "n8n_execution_timeout_max" {
  description = "Maximum execution timeout users can configure in seconds (-1 to disable). Must not be below n8n_execution_timeout, which is the value it is meant to cap."
  type        = number
  default     = 7200
  nullable    = false

  validation {
    condition     = var.n8n_execution_timeout_max == floor(var.n8n_execution_timeout_max) && (var.n8n_execution_timeout_max == -1 || var.n8n_execution_timeout_max > 0)
    error_message = "n8n_execution_timeout_max must be a whole number of seconds greater than 0, or exactly -1 to disable the cap."
  }

  validation {
    # Skipped when either side is -1: an unlimited cap is above every finite
    # default, and an unlimited default under a finite cap is the caller's
    # business to reconcile, not a contradiction this module can settle.
    condition     = var.n8n_execution_timeout_max == -1 || var.n8n_execution_timeout == -1 || var.n8n_execution_timeout_max >= var.n8n_execution_timeout
    error_message = "n8n_execution_timeout_max must be at least n8n_execution_timeout: it is the ceiling users may raise the default to, so a ceiling below the default describes a range with nothing in it."
  }
}

variable "n8n_execution_concurrency_limit" {
  description = "Maximum concurrent production executions per worker process, set on workers as N8N_CONCURRENCY_PRODUCTION_LIMIT in the chart's env.worker map (chart 2.0.0 removed executions.concurrency.productionLimit). Emitted only when it is not -1. -1 (the default) is n8n's own default: no limit is set, each worker is bounded only by n8n_worker_concurrency (or n8n's own default of 10 if that is also unset), which is what lets KEDA's queue-depth scaling distribute a burst across new worker replicas instead of leaving them idle behind one worker already saturated. Any other value replaces the --concurrency flag on every worker independently (n8n's worker.ts reads N8N_CONCURRENCY_PRODUCTION_LIMIT first, see docs/operations.md's \"How worker concurrency and scale-out interact\" section): it is still a per-worker ceiling, not a shared pool-wide one, so total in-flight production executions across the pool becomes replicas x n8n_execution_concurrency_limit, scaling with however many replicas KEDA adds, the same way the default concurrency itself scales. n8n_worker_concurrency must be left null while this is set to anything other than -1, since chart 2.0 fails the Helm render outright when both reach a worker (see the validation below, which enforces that). Chart 1.x also rendered this variable on the main pod; chart 2.0 delivers it to workers only, where this module's queue-mode topology runs every production execution."
  type        = number
  default     = -1
  # null means nothing the module can act on: it would read as "set" in the
  # cross-check below (null != -1) yet render as an unset limit. nullable =
  # false makes an explicit null from a caller fall back to -1.
  nullable = false

  validation {
    condition     = var.n8n_execution_concurrency_limit == -1 || (var.n8n_execution_concurrency_limit == floor(var.n8n_execution_concurrency_limit) && var.n8n_execution_concurrency_limit >= 1)
    error_message = "n8n_execution_concurrency_limit must be -1 (disabled, n8n_worker_concurrency or n8n's own default governs instead) or a whole number of 1 or greater."
  }

  validation {
    # Hosted here rather than on n8n_worker_concurrency because Terraform
    # forbids two variables' validations from referencing each other (a
    # cycle); n8n_queue_worker_lock_renew_time's cross-check against
    # n8n_queue_worker_lock_duration is the same pattern.
    condition     = var.n8n_worker_concurrency != null ? var.n8n_execution_concurrency_limit == -1 : true
    error_message = "n8n_worker_concurrency and n8n_execution_concurrency_limit both set each worker's concurrency: n8n uses n8n_execution_concurrency_limit (N8N_CONCURRENCY_PRODUCTION_LIMIT) and ignores n8n_worker_concurrency (the --concurrency flag) whenever this is not -1, and chart 2.0 fails the Helm render outright when both reach a worker. Leave n8n_execution_concurrency_limit at -1 while n8n_worker_concurrency is set, or clear n8n_worker_concurrency (leave it null) to control concurrency through n8n_execution_concurrency_limit instead."
  }
}

variable "n8n_pruning_max_age" {
  description = "Maximum age of execution records to retain, in hours (336 = 14 days)"
  type        = number
  default     = 336
  nullable    = false

  validation {
    condition     = var.n8n_pruning_max_age == floor(var.n8n_pruning_max_age) && var.n8n_pruning_max_age >= 1
    error_message = "n8n_pruning_max_age must be a whole number of hours of at least 1."
  }
}

variable "n8n_pruning_max_count" {
  description = "Maximum number of execution records to retain (0 = no limit)"
  type        = number
  default     = 10000
  nullable    = false

  validation {
    condition     = var.n8n_pruning_max_count == floor(var.n8n_pruning_max_count) && var.n8n_pruning_max_count >= 0
    error_message = "n8n_pruning_max_count must be a whole number of at least 0, where 0 means no count limit."
  }
}

variable "n8n_pruning_enabled" {
  description = "Whether n8n deletes old execution records on a schedule, rendered as the chart's executions.pruning.enabled. True by default, matching today's hardcoded behavior and n8n's own default, which keeps the execution tables from growing without bound. Set false to retain every execution indefinitely, which is what a compliance requirement to keep execution records needs; budget the storage for it, because nothing else trims those tables. n8n_pruning_max_age and n8n_pruning_max_count still render alongside enabled = false: the chart gates both on pruning.enabled itself, so they cost nothing there and stay visible in the rendered values as the policy that resumes if pruning is switched back on."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_pruning_soft_delete_interval" {
  description = "Minutes between the sweeps that mark executions past the retention policy as deleted, rendered as EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL through the chart's executions.pruning.softDeleteInterval. Null (the default) omits the key, leaving the chart's own default (60) in place, matching what this module has always rendered. This is the cadence at which n8n_pruning_max_age and n8n_pruning_max_count are actually enforced; the records then wait out n8n_pruning_hard_delete_buffer before the hard-delete sweep removes them for good. Only meaningful while n8n_pruning_enabled is true."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_pruning_soft_delete_interval == null ? true : (var.n8n_pruning_soft_delete_interval == floor(var.n8n_pruning_soft_delete_interval) && var.n8n_pruning_soft_delete_interval >= 1)
    error_message = "n8n_pruning_soft_delete_interval must be a whole number of minutes of at least 1, or null to leave the chart's own default (60) in place. The chart omits the env var at 0, which silently reverts to that default rather than disabling the sweep, so 0 is not offered."
  }
}

variable "n8n_pruning_hard_delete_interval" {
  description = "Minutes between the sweeps that permanently remove soft-deleted executions, rendered as EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL through the chart's executions.pruning.hardDeleteInterval. Null (the default) omits the key, leaving the chart's own default (15) in place, matching what this module has always rendered. Shorter intervals reclaim database space sooner at the cost of more frequent delete load; longer ones batch the work. Only meaningful while n8n_pruning_enabled is true."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_pruning_hard_delete_interval == null ? true : (var.n8n_pruning_hard_delete_interval == floor(var.n8n_pruning_hard_delete_interval) && var.n8n_pruning_hard_delete_interval >= 1)
    error_message = "n8n_pruning_hard_delete_interval must be a whole number of minutes of at least 1, or null to leave the chart's own default (15) in place. The chart omits the env var at 0, which silently reverts to that default rather than disabling the sweep, so 0 is not offered."
  }
}

variable "n8n_pruning_hard_delete_buffer" {
  description = "Hours an execution marked for deletion is kept before it is actually removed from the database, rendered as EXECUTIONS_DATA_HARD_DELETE_BUFFER through the chart's executions.pruning.hardDeleteBuffer. Null (the default) omits the key, leaving the chart's own default (1) in place, matching what this module has always rendered. Pruning is two-phase: records past the retention policy are first soft-deleted (hidden from the UI, recoverable), and only hard-deleted after this buffer, so the buffer is the undo window. Only meaningful while n8n_pruning_enabled is true."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_pruning_hard_delete_buffer == null ? true : (var.n8n_pruning_hard_delete_buffer == floor(var.n8n_pruning_hard_delete_buffer) && var.n8n_pruning_hard_delete_buffer >= 1)
    error_message = "n8n_pruning_hard_delete_buffer must be a whole number of hours of at least 1, or null to leave the chart's own default (1) in place. The chart omits the env var at 0, which silently reverts to that default rather than meaning no buffer, so 0 is not offered."
  }
}

variable "n8n_execution_data_storage_mode" {
  description = "Where n8n stores the data of each new execution. Maps to N8N_EXECUTION_DATA_STORAGE_MODE. 'database' (the default) keeps execution data in PostgreSQL, matching n8n's own default, and emits no env var. 'filesystem' is deliberately not accepted: pod filesystems are ephemeral and unshared in this module's queue-mode topology, so execution data written there would be lost on reschedule and invisible to the other pods. Object-storage offload is not offered on this platform either: the module provisions no bucket, because it will not own a stateful data service on a cluster whose lifecycle it does not control. Execution-data writes are usually the dominant write load on the n8n database at volume, so if that becomes the constraint, the lever is pruning (n8n_pruning_max_age / n8n_pruning_max_count) or an external Postgres sized for it."
  type        = string
  default     = "database"
  nullable    = false

  validation {
    condition     = var.n8n_execution_data_storage_mode == "database"
    error_message = "n8n_execution_data_storage_mode must be \"database\" (n8n's default, execution data in PostgreSQL). \"filesystem\" is unsupported because pod filesystems are ephemeral and unshared in queue mode, and \"s3\" because this module provisions no bucket and disables the chart's object-storage block, so setting it would tell n8n to offload to storage that was never configured. Wire an external bucket by hand instead: see docs/operations.md."
  }
}

variable "n8n_executions_data_save_on_success" {
  description = <<-EOT
    Whether n8n persists execution data for SUCCESSFUL executions: "all" or "none".
    Verified against n8n's docs (docs.n8n.io, Executions environment variables):
    EXECUTIONS_DATA_SAVE_ON_SUCCESS is an enum of "all" or "none", defaulting to
    "all" when unset.

    THE REASON THIS EXISTS AS A VARIABLE. The chart renders
    EXECUTIONS_DATA_SAVE_ON_SUCCESS from this values path (executions.data.saveOnSuccess)
    unconditionally. If a caller ALSO sets the same name through n8n_extra_env, the
    main and worker Deployments end up with the key listed twice in one container's
    env list. That is not merely untidy, it silently breaks updates: the merge key
    for a container env list is name, so a duplicated name makes Kubernetes'
    strategic-merge-patch ambiguous, and a later change can land on one occurrence
    while leaving the other stale. Kubernetes then honours the LAST entry at
    container start, so the stale value wins and the pod runs a configuration
    nobody selected.

    Set the value HERE. n8n_extra_env rejects every EXECUTIONS_DATA_SAVE_* name the
    chart renders from this values path outright at plan time (see
    local.n8n_managed_env_names).
  EOT
  type        = string
  default     = "all"
  nullable    = false

  validation {
    condition     = contains(["all", "none"], var.n8n_executions_data_save_on_success)
    error_message = "n8n_executions_data_save_on_success must be \"all\" or \"none\"."
  }
}

variable "n8n_executions_data_save_on_error" {
  description = <<-EOT
    Whether n8n persists execution data for FAILED executions: "all" or "none".
    Verified against n8n's docs (docs.n8n.io, Executions environment variables):
    EXECUTIONS_DATA_SAVE_ON_ERROR is an enum of "all" or "none", defaulting to
    "all" when unset.

    Same duplicate-key hazard as n8n_executions_data_save_on_success: set it
    here, never through n8n_extra_env, which rejects this exact name outright
    at plan time (see local.n8n_managed_env_names).
  EOT
  type        = string
  default     = "all"
  nullable    = false

  validation {
    condition     = contains(["all", "none"], var.n8n_executions_data_save_on_error)
    error_message = "n8n_executions_data_save_on_error must be \"all\" or \"none\"."
  }
}

variable "n8n_executions_data_save_on_progress" {
  description = <<-EOT
    Whether n8n saves execution data as each node executes, not just at the end
    of the run. Maps to the chart's executions.data.saveOnProgress
    (EXECUTIONS_DATA_SAVE_ON_PROGRESS on the pods). n8n's own default is false,
    and this variable defaults to the same, so no existing deployment's
    rendered values change. Enabling it adds a database write per node
    execution, which is a real cost at high throughput; it earns that cost
    when you need mid-run progress to survive a crash.

    Same duplicate-key hazard as n8n_executions_data_save_on_success: the
    chart renders this key unconditionally, so set it here, never through
    n8n_extra_env, which rejects this exact name outright at plan time (see
    local.n8n_managed_env_names).
  EOT
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_executions_data_save_manual_executions" {
  description = <<-EOT
    Whether n8n persists execution data for MANUAL executions (runs started
    from the editor). Maps to the chart's executions.data.saveManualExecutions
    (EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS on the pods). n8n's own default is
    true, and this variable defaults to the same, so no existing deployment's
    rendered values change.

    Same duplicate-key hazard as n8n_executions_data_save_on_success: the
    chart renders this key unconditionally, so set it here, never through
    n8n_extra_env, which rejects this exact name outright at plan time (see
    local.n8n_managed_env_names).
  EOT
  type        = bool
  default     = true
  nullable    = false
}

# ── Graceful shutdown ─────────────────────────────────────────────────────────

variable "n8n_termination_grace_period" {
  description = "Seconds n8n is given after SIGTERM to finish in-flight work before the kubelet force-kills the pod. MINIMUM: do not lower below 60. Workers need time to finish in-flight executions before being terminated. This sets two things that have to agree, on main, worker and webhook processor alike: N8N_GRACEFUL_SHUTDOWN_TIMEOUT, which is how long n8n believes it has, and the pod's own terminationGracePeriodSeconds, which is when the kubelet stops asking. The pod's period is this value plus n8n_prestop_sleep, because the two clocks do not start together: Kubernetes begins the grace period when the pod is marked for deletion, runs the preStop hook, and only sends SIGTERM once that hook returns, so n8n's budget starts one drain sleep late and the pod needs the sum for this number to be honoured. The two-clocks wiring has been observed live: with a 20-second sleep and a 120-second budget, all three Deployments rendered terminationGracePeriodSeconds = 140, and SIGTERM landed 20.38 seconds after the delete request, after the hook returned, not alongside it."
  type        = number
  default     = 60

  validation {
    condition     = var.n8n_termination_grace_period == floor(var.n8n_termination_grace_period) && var.n8n_termination_grace_period >= 60
    error_message = "n8n_termination_grace_period must be a whole number of at least 60 seconds. Sixty is the floor because in-flight executions need it. Whole numbers because this input is added to n8n_prestop_sleep to size the pod's terminationGracePeriodSeconds, which Kubernetes types as an integer: a fraction anywhere in the sum makes the API server reject the Deployment at apply, after the plan has said yes."
  }
}

variable "n8n_prestop_sleep" {
  description = "Seconds the preStop hook sleeps before SIGTERM is sent, giving the ingress controller and the cluster's proxy time to remove the pod from their endpoint lists while it is still serving. Without the gap a rollout drops requests that were routed microseconds before the pod left the Service, which shows up as occasional 502s during an otherwise clean deploy. Rendered as the chart's lifecycle preStop command on main, worker and webhook processor. It also extends the pod's terminationGracePeriodSeconds, because SIGTERM is not sent until this hook returns and n8n's own shutdown budget only starts then; see n8n_termination_grace_period. MINIMUM: do not lower below 10."
  type        = number
  default     = 10
  nullable    = false

  validation {
    condition     = var.n8n_prestop_sleep == floor(var.n8n_prestop_sleep) && var.n8n_prestop_sleep >= 10
    error_message = "n8n_prestop_sleep must be a whole number of at least 10 seconds. Ten is the floor because that is what an ingress controller and kube-proxy need to drop the pod from their endpoint lists. Whole numbers because this input is added to n8n_termination_grace_period to size the pod's terminationGracePeriodSeconds, which Kubernetes types as an integer: `sleep 10.5` is valid in the hook, but a 70.5 second grace period makes the API server reject the Deployment at apply, after the plan has said yes."
  }
}

variable "n8n_webhook_pdb_enabled" {
  description = "When true (the default), the module creates a PodDisruptionBudget with maxUnavailable = 1 for the webhook processor Deployment, so a voluntary node drain (a Talos node upgrade, cluster-autoscaler scale-down, kubectl drain) evicts at most one webhook processor at a time. The n8n chart (2.0.0, the default) renders a budget for the main pods only, and only when main runs more than one replica (n8n-io/n8n-hosting#228), which this module never does, so without this every webhook processor could be stopped in the same second. maxUnavailable rather than minAvailable: minAvailable = 1 on a one-replica Deployment blocks every voluntary eviction and stalls drains, the trap cnpg_pdb_enabled documents for a single-instance CloudNativePG cluster. With n8n_webhook_hpa_min_replicas = 1 the budget permits evicting the only replica and protects nothing; it earns its keep once the Deployment runs two or more. Set to false to manage your own budget, or if a budget you already run already selects these pods (two budgets selecting the same pod make the Eviction API refuse it even when both would allow a disruption). A budget you own named n8n-webhook-processor in this namespace makes the apply fail with \"already exists\". Voluntary-disruption guard only: Talos can still proceed by force after a drain timeout without honoring it."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_worker_pdb_enabled" {
  description = "When true (the default), the module creates a PodDisruptionBudget with maxUnavailable = 1 for the default worker Deployment, so a voluntary node drain evicts at most one worker at a time. The n8n chart (2.0.0, the default) renders a budget for the main pods only, and only when main runs more than one replica (n8n-io/n8n-hosting#228), which this module never does. maxUnavailable rather than minAvailable, for the same reason cnpg_pdb_enabled gives for a single-instance CloudNativePG cluster: minAvailable = 1 on a one-replica Deployment blocks every voluntary eviction and stalls drains. At the default n8n_worker_keda_min_replicas = 1 this budget therefore protects nothing until KEDA (or the CPU HPA) runs two or more workers; raising that floor is what makes it effective, at the cost of one more pod. At n8n_worker_keda_min_replicas = 0 it selects no pods while KEDA has the workers scaled to zero, so it is inert then and blocks nothing; it applies again as soon as KEDA scales workers up. Evicted workers still depend on n8n_termination_grace_period for in-flight executions. Set to false to manage your own budget, or if a budget you already run already selects these pods. A budget you own named n8n-worker in this namespace makes the apply fail with \"already exists\"."
  type        = bool
  default     = true
  nullable    = false
}

# ── Task runners ──────────────────────────────────────────────────────────────

variable "n8n_task_runners_enabled" {
  description = "Enable task runner sidecars for isolated JavaScript and Python code execution"
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_task_runner_image_repository" {
  description = "Container image repository for the task runner sidecar, without a tag (e.g. \"registry.example.com/n8nio/runners\"). When it is null (the default), the Helm chart's own repository applies (currently `n8nio/runners`). Use it to pull the runner image from a mirror or a custom build, independently of n8n_image_repository. Set the tag through n8n_task_runner_image_tag, not here. The image has to be pullable from the cluster, so a private registry needs its credentials listed in n8n_image_pull_secrets unless your nodes are already authenticated to it. Has no effect when n8n_task_runners_enabled is false."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_task_runner_image_repository == null ? true : can(regex(local.image_repository_regex, var.n8n_task_runner_image_repository))
    error_message = "n8n_task_runner_image_repository must be a bare image repository reference that Docker can pull: an optional registry host with an optional port, then one or more lowercase path components (e.g. \"myregistry.example.com/n8nio/runners\", \"registry.internal:5000/runners\", \"n8nio/runners\"). No scheme (\"https://\"), no whitespace, no uppercase path components, and no empty label anywhere, which rules out a trailing slash, a doubled slash, and a doubled dot. Set to null to use the chart's default (n8nio/runners)."
  }

  validation {
    condition     = var.n8n_task_runner_image_repository == null ? true : !can(regex(":", reverse(split("/", var.n8n_task_runner_image_repository))[0]))
    error_message = "n8n_task_runner_image_repository must not include a tag or digest, because the chart appends the tag itself. Pass the version via n8n_task_runner_image_tag instead (e.g. n8n_task_runner_image_repository = \"myregistry.example.com/n8nio/runners\", n8n_task_runner_image_tag = \"2.27.4\")."
  }

  validation {
    # Same normalized-path length rule as n8n_image_repository, which explains
    # it. Inlined in both because a local shared by the two inputs makes each
    # validation depend on the other variable, which Terraform reports as a cycle.
    condition = var.n8n_task_runner_image_repository == null ? true : length(join("", [
      can(regex("^(?:(?:docker\\.io|index\\.docker\\.io)/)?[^/]+$", var.n8n_task_runner_image_repository)) ? "library/" : "",
      can(regex("^(?:localhost|[^/_]*[.:A-Z][^/_]*)/", var.n8n_task_runner_image_repository)) ? regex("(?s)^[^/]+/(.*)$", var.n8n_task_runner_image_repository)[0] : var.n8n_task_runner_image_repository,
    ])) <= 255
    error_message = "n8n_task_runner_image_repository's repository path must be 255 characters or fewer, Docker's limit. The path is measured without the registry host, and a single-component Docker Hub name counts its implicit \"library/\" prefix."
  }
}

variable "n8n_task_runner_image_tag" {
  description = "Image tag for the task runner sidecar (`n8nio/runners`). When it is null (the default), the chart falls back to the n8n application image's tag, which is the right behavior as long as that tag is a published n8n version. Set this to the underlying n8n version when running a custom application image whose tag is not one (e.g. n8n_image_tag = \"3.4.1-mypackages\" together with n8n_task_runner_image_tag = \"3.4.1\"); otherwise the sidecar tries to pull `n8nio/runners:3.4.1-mypackages` and every worker pod stays in ImagePullBackOff. Reproduced on a live cluster, where kubelet reported `docker.io/n8nio/runners:<tag>: not found`; because the release waits for readiness, the apply blocks and then fails rather than completing with broken pods. Queue mode is always on in this module, and the chart puts the runner sidecar on worker pods only in that mode (n8n runs every execution on workers), so main and webhook-processor pods never carry one and are unaffected. The tag should match the n8n version in the application image, since the runner protocol is versioned with n8n. Ignored when n8n_task_runners_enabled = false."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_task_runner_image_tag == null ? true : can(regex("^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$", var.n8n_task_runner_image_tag))
    error_message = "n8n_task_runner_image_tag must be a non-empty string with no whitespace, containing only alphanumeric characters, dots, underscores, and hyphens (e.g. \"2.27.4\"). Set to null to inherit the n8n application image's tag."
  }
}

variable "n8n_task_runner_cpu_request" {
  description = "CPU request for task runner sidecar containers (e.g. 200m, 500m)"
  type        = string
  default     = "200m"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_task_runner_cpu_request))
    error_message = "n8n_task_runner_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_task_runner_cpu_limit" {
  description = "CPU limit for task runner sidecar containers (e.g. 1, 2000m). Size this against Python workloads specifically: the Python runner executes each task in a forked child process (multiprocessing with the forkserver start method), so it is genuinely CPU-hungry in a way that \"it's only a sidecar\" does not suggest. On a Python Code-node benchmark this was the dominant of the two runner-throughput levers, worth 3.8x on its own against 2.2x for n8n_task_runner_max_concurrency, and 6.6x with both raised. JavaScript Code nodes on the same workload ran roughly 20x faster than Python ones and are not where this bites."
  type        = string
  default     = "1"

  validation {
    # The subset of Kubernetes' quantity grammar that scaling.tf's capacity
    # model can read. Restricting to it is the point: an unreadable quantity
    # makes local.n8n_cpu_requests_readable false, which collapses the peak-CPU
    # figure to zero and lets check.autoscaling_maxima_fit_node_capacity pass
    # vacuously. Kubernetes would still reject the value at apply, but only
    # after a plan that claimed the maxima fit.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.n8n_task_runner_cpu_limit))
    error_message = "n8n_task_runner_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"). Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "n8n_task_runner_memory_request" {
  description = "Memory request for task runner sidecar containers (e.g. 512Mi, 1Gi)"
  type        = string
  default     = "512Mi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_task_runner_memory_request))
    error_message = "n8n_task_runner_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_task_runner_memory_limit" {
  description = "Memory limit for task runner sidecar containers (e.g. 1Gi, 2Gi)"
  type        = string
  default     = "1Gi"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.n8n_task_runner_memory_limit))
    error_message = "n8n_task_runner_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes). \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "n8n_task_runner_auto_shutdown_timeout" {
  description = "Seconds of inactivity before an idle task-runner process exits. Maps to taskRunners.launcher.autoShutdownTimeout, which the chart renders into the task-runner SIDECAR's environment as N8N_RUNNERS_AUTO_SHUTDOWN_TIMEOUT, not into the n8n containers, where the launcher does not run. Set to 0 to disable idle shutdown entirely: the runner process the launcher spawns checks `idleTimeout === 0` and skips arming its timer. The trade is a resident runner process against cold-start latency, and the cold start is not small: a Code node that takes ~17ms on a warm runner takes several seconds on a cold one, because the launcher has to start the Node or Python process before the task can run. Leave the default if runner memory matters more than first-request latency; set 0 for latency-sensitive workflows that fire intermittently. The timer is per runner process and resets after each task, not after the sidecar starts: a workflow whose Code nodes fire less often than this many seconds apart pays the cold start on every single execution, even under what looks like constant traffic from the outside, because each gap between tasks is long enough to let the runner shut down before the next one arrives."
  type        = number
  default     = 15
  nullable    = false

  validation {
    condition     = var.n8n_task_runner_auto_shutdown_timeout == floor(var.n8n_task_runner_auto_shutdown_timeout) && var.n8n_task_runner_auto_shutdown_timeout >= 0
    error_message = "n8n_task_runner_auto_shutdown_timeout must be a whole number of seconds of at least 0, where 0 disables idle shutdown and keeps the runner process resident."
  }
}

variable "n8n_task_runner_max_concurrency" {
  description = "Maximum number of tasks a single task-runner process will execute at once, wired to N8N_RUNNERS_MAX_CONCURRENCY through the env-overrides block of the n8n-task-runners.json ConfigMap the release mounts, which is what puts it in the runner process rather than in the n8n containers where nothing reads it. Applies to both the JavaScript and the Python runner. Leave null (the default) to keep each runner's own default, which are not the same number: 10 for JavaScript, 5 for Python. Raising it is the cheaper of the two runner-throughput levers, because more overlap costs no extra CPU request where n8n_task_runner_cpu_limit does, but it is the smaller one: on a Python Code-node benchmark, 5 to 15 alone gave 2.2x, the CPU limit alone gave 3.8x, and both together 6.6x. Note that runner saturation is invisible to queue-depth autoscaling: at 5 concurrent the Redis queue never grew while requests still took 17s, so KEDA saw nothing to scale. Per-pod runner capacity and pod count are not substitutes for each other."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_task_runner_max_concurrency == null || try(var.n8n_task_runner_max_concurrency >= 1, false)
    error_message = "n8n_task_runner_max_concurrency must be at least 1, or null to leave each runner on its own default. 0 would render a runner that accepts no tasks."
  }
}

variable "n8n_task_runner_request_timeout" {
  description = "Seconds n8n waits for a task runner to accept a Code node task. Wired to the N8N_RUNNERS_TASK_REQUEST_TIMEOUT env var on the main pod. Increase if Code nodes fail with 'task request timed out' under high concurrency (many parallel Code nodes competing for the single runner sidecar). This governs the wait for a runner to pick the task up; n8n_task_runner_timeout governs how long the task may then run."
  type        = number
  default     = 300
  nullable    = false

  validation {
    condition     = var.n8n_task_runner_request_timeout == floor(var.n8n_task_runner_request_timeout) && var.n8n_task_runner_request_timeout > 0
    error_message = "n8n_task_runner_request_timeout must be a whole number of seconds greater than 0. There is no disabled spelling for this one: 0 would abandon every Code node task before a runner could accept it."
  }
}

variable "n8n_task_runner_python_enabled" {
  description = "Whether the task runner launcher config the module mounts starts the Python runner. True by default. Chart 2.0 removed taskRunners.nativePythonRunner and n8n 3.0 no longer reads N8N_NATIVE_PYTHON_RUNNER: Python runs when the launcher config lists a Python runner, which is what the n8nio/runners image's own config does. This module mounts its own launcher config (task_runners_config.tf, through taskRunners.customConfig), so the input acts there: false leaves the Python runner out of it, the launcher never starts one, and Python Code nodes cannot run, while JavaScript is unaffected. Has no effect when n8n_task_runners_enabled = false, which mounts no launcher config at all."
  type        = bool
  default     = true
}

variable "n8n_python_stdlib_allow" {
  description = "Comma-separated stdlib modules the Python task runner may import, or '*' alone for all of stdlib. Chart default is empty (blocks everything, including basic modules like time / math). Renders into the n8n-task-runners.json ConfigMap the release mounts. The wildcard must stand alone: the runner's own parser (parse_allowlist in the task-runner-python package) raises ConfigurationError on '*' mixed with named modules and the runner refuses to start, so that mix is rejected here at plan time instead of surfacing as every main and worker pod crash-looping on the sidecar."
  type        = string
  default     = "*"
  nullable    = false

  validation {
    condition     = var.n8n_python_stdlib_allow == "*" || !strcontains(var.n8n_python_stdlib_allow, "*")
    error_message = "n8n_python_stdlib_allow must be exactly \"*\" or a comma-separated list with no wildcard. The Python runner rejects '*' mixed with named modules (ConfigurationError) and refuses to start."
  }
}

variable "n8n_python_external_allow" {
  description = "Comma-separated PyPI packages the Python task runner may import. Empty (the default) restricts imports to stdlib only."
  type        = string
  default     = ""
  nullable    = false
}

variable "n8n_js_builtin_allow" {
  description = "Node.js builtins allowed inside Code (JavaScript) nodes. Chart default: 'crypto'."
  type        = string
  default     = "crypto"
  nullable    = false
}

variable "n8n_js_external_allow" {
  description = "External npm modules allowed inside Code (JavaScript) nodes. Chart default: 'moment'."
  type        = string
  default     = "moment"
  nullable    = false
}

# ── PostgreSQL ────────────────────────────────────────────────────────────────

variable "postgres_backend" {
  description = "Which Postgres backend n8n connects to. \"cnpg\" (the default) deploys an in-cluster CloudNativePG Cluster CR (postgres_cnpg.tf) and requires the CNPG operator installed cluster-wide; the operator generates the credentials into its own `<cluster>-app` Secret, so no password input is needed. \"external\" is the bring-your-own path: no module-managed database, caller supplies db_host + db_password (or db_password_secret_ref)."
  type        = string
  default     = "cnpg"
  nullable    = false

  validation {
    condition     = contains(["cnpg", "external"], var.postgres_backend)
    error_message = "postgres_backend must be one of: cnpg, external."
  }
}

variable "cnpg_instances" {
  description = "Number of CNPG Postgres instances (primary + replicas). Only used when postgres_backend = \"cnpg\"."
  type        = number
  default     = 1
  nullable    = false

  validation {
    condition     = var.cnpg_instances == floor(var.cnpg_instances) && var.cnpg_instances >= 1
    error_message = "cnpg_instances must be a whole number of at least 1. It counts Postgres pods, and the CNPG API types it as an integer, so a fraction is rejected by the cluster at apply rather than here."
  }
}

variable "cnpg_storage_size" {
  description = "PVC size for each CNPG Postgres instance. Only used when postgres_backend = \"cnpg\"."
  type        = string
  default     = "10Gi"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.cnpg_storage_size))
    error_message = "cnpg_storage_size must be a Kubernetes quantity such as \"10Gi\", the same shape every memory input here enforces. A malformed quantity is rejected by the API server at apply, after the plan has said yes."
  }
}

variable "cnpg_storage_class" {
  description = "StorageClass for CNPG PVCs. Empty string uses the cluster default. Only used when postgres_backend = \"cnpg\"."
  type        = string
  default     = ""
  nullable    = false
}

variable "cnpg_cpu_request" {
  description = "CPU request for each CNPG Postgres pod (e.g. 500m, 1000m). Only used when postgres_backend = \"cnpg\". Null (the default) renders no CPU request, the BestEffort scheduling this module has always produced; the database then competes for CPU with no claim on it, which is worth sizing deliberately rather than leaving implicit on a cluster you expect to come under memory or CPU pressure. Counted into the capacity model (scaling.tf) only while set."
  type        = string
  default     = null

  validation {
    condition     = var.cnpg_cpu_request == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.cnpg_cpu_request))
    error_message = "cnpg_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"500m\"), or null. Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "cnpg_cpu_limit" {
  description = "CPU limit for each CNPG Postgres pod (e.g. 2000m). Only used when postgres_backend = \"cnpg\". Null (the default) renders no CPU limit."
  type        = string
  default     = null

  validation {
    condition     = var.cnpg_cpu_limit == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.cnpg_cpu_limit))
    error_message = "cnpg_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"2000m\"), or null. Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "cnpg_memory_request" {
  description = "Memory request for each CNPG Postgres pod (e.g. 1Gi). Only used when postgres_backend = \"cnpg\". Null (the default) renders no memory request."
  type        = string
  default     = null

  validation {
    condition     = var.cnpg_memory_request == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.cnpg_memory_request))
    error_message = "cnpg_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes), or null. \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "cnpg_memory_limit" {
  description = "Memory limit for each CNPG Postgres pod (e.g. 2Gi). Only used when postgres_backend = \"cnpg\". Null (the default) renders no memory limit."
  type        = string
  default     = null

  validation {
    condition     = var.cnpg_memory_limit == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.cnpg_memory_limit))
    error_message = "cnpg_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes), or null. \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "cnpg_postgres_image_tag" {
  description = "Postgres image tag for CNPG (`ghcr.io/cloudnative-pg/postgresql:<tag>`). Only used when postgres_backend = \"cnpg\". Defaults to \"18-minimal-trixie\", the supported upstream spelling of a rolling major (the major version, the image type, and the Debian release the image is built on) on the PostgreSQL major current n8n supports. An existing cluster created on this module's previous default (the bare `16`) must pin that tag here BEFORE taking a module version with this default, then plan the move to 18 as its own change: letting the new default reach a running cluster requests a major upgrade the in-place path cannot serve, since this jump also crosses Debian releases (see the changelog entry for this default). Whatever minor that tag points at is what a newly created instance pulls. Note what that does and does not do. It does not roll a running cluster, because the tag string does not change and CloudNativePG has no new image reference to act on; the newer minor arrives whenever an instance is next recreated for some other reason. Nor is even that guaranteed, since a rolling tag resolves at pull time and the default pull policy for a non-latest tag is IfNotPresent: an instance recreated on a node that already cached this tag keeps the minor that node cached, so two instances of the same cluster can sit on different minors. To take a minor deliberately, bump this to the version you want, which does change the Cluster spec and does trigger CNPG's controlled rolling restart, or drive it from an operator ImageCatalog instead. Leaving this unpinned while n8n_image_tag is pinned is deliberate: a PostgreSQL minor is security and bug fixes only and is data and wire compatible with the rest of its major, while an n8n upgrade runs one-way schema migrations. The bare `16` and `16.10` spellings are still accepted and still resolve, but upstream has deprecated them for removal when the bullseye images reach end of life, and they name the `system` images, the one type that still ships the Barman Cloud binaries. The minimal and standard images do not, so the in-tree `cnpg_backup` form (spec.backup.barmanObjectStore) cannot archive WAL from them: that pairing needs either a deprecated system tag or the Barman Cloud Plugin wired through `cnpg_plugins`, and a plan-time check warns when `cnpg_backup` is set against an image type that cannot serve it. Changing the MAJOR version is a different matter entirely, and not one this module guards. Current CloudNativePG treats a higher major declared here as a request for an offline in-place upgrade: it shuts down every pod in the cluster, replicas included, runs pg_upgrade in a job, and brings the cluster back on the new major. The database is unavailable for the whole of it, so this is not an edit to make casually from tfvars. If the job fails, reverting this input to the previous major lets the operator drop the failed job and restart on the original version, and no data is modified in the attempt. Both halves of that have been exercised on a real cluster: letting this default reach a cluster created on `16` launched the in-place upgrade job and it failed exactly as described: the trixie-based job pod cannot execute the old bullseye binaries (libssl.so.1.1 missing), before pg_upgrade could even compare catalogs, and reverting the tag brought the cluster back healthy in under a minute with the data intact. It is also conditional: CNPG supports the in-place path only between images built on the same operating system distribution, so a bump that also crosses from bullseye to bookworm or trixie is not this upgrade whatever the version numbers say, and the extensions on both sides being compatible is your responsibility rather than the operator's. Take a backup first and rehearse it somewhere that does not matter. Operators old enough to lack the in-place path, anyone crossing distributions, and anyone who cannot take the downtime, need the blue/green route instead: a second Cluster and either a dump/restore or logical replication."
  type        = string
  default     = "18-minimal-trixie"
  nullable    = false

  validation {
    # A version, optionally followed by the image type, distribution and build
    # timestamp the upstream tags carry: "16", "16.10", "16-minimal-trixie",
    # "16.10-standard-bookworm", "16.10-202511051200-minimal-trixie". The
    # suffixes are deliberately not enumerated, because the set of types and
    # distributions changes without this module having any say in it.
    #
    # What this does reject is the shapes that quietly resolve to something
    # else: an empty string (which renders a trailing colon and no tag, an
    # invalid reference rather than a floating one), a leading "v", and a tag
    # carrying a registry or a digest.
    #
    # Each suffix segment has to start with an alphanumeric, which is what
    # keeps "16.10-." and "16.10-minimal..trixie" out. That is a house rule
    # rather than the reference grammar. The OCI production for a tag is
    # [a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}, which admits both of those, and
    # underscores besides, as well-formed references that simply have nothing
    # behind them upstream. n8n_image_tag validates against that real grammar,
    # because any string at all can be a legitimate tag on a custom n8n build.
    # Here the set of tags upstream publishes is narrow and known, so the
    # tighter rule turns a typo into a plan error instead of a pod sat on
    # ImagePullBackOff. The cost is that it would also reject a legal tag in
    # some shape upstream has not used yet; widen it if that day comes.
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(-[0-9A-Za-z]+(\\.[0-9A-Za-z]+)*)*$", var.cnpg_postgres_image_tag))
    error_message = "cnpg_postgres_image_tag must start with a PostgreSQL major (\"16\") or major.minor (\"16.10\"), optionally followed by the image type and distribution (\"16.10-minimal-trixie\"). No leading \"v\", no digest, no empty string, and no dot that does not sit between two alphanumerics. That last one is stricter than a registry would be, deliberately: the tag is interpolated straight into the Cluster's imageName, where anything upstream does not publish surfaces as a pod that cannot pull rather than as a plan error."
  }

  validation {
    # The image reference grammar caps a tag at 128 characters, and the runtime
    # parses the reference before it contacts anything, so a longer one is not
    # a pull that fails, it is a reference that never parses: the pod reports
    # InvalidImageName and no registry is ever asked. Nothing in that names the
    # input that produced it.
    condition     = length(var.cnpg_postgres_image_tag) <= 128
    error_message = "cnpg_postgres_image_tag must be 128 characters or fewer, which is the limit the image reference grammar sets on a tag. A longer one does not fail as a pull error: the container runtime cannot parse the reference at all, and the pod reports InvalidImageName."
  }
}

variable "cnpg_pdb_enabled" {
  description = "Whether CloudNativePG maintains a PodDisruptionBudget over the Postgres primary (the Cluster's `spec.enablePDB`). Null (the default) decides from cnpg_instances: off for a single instance, on for two or more. That split is the point. CNPG's budget is minAvailable = 1 over the primary, so on a single-instance cluster, which is this module's default, allowed disruptions is 0 and the node hosting Postgres can never be drained: `kubectl drain` hangs and a Talos node upgrade stalls in drain rather than failing. With replicas the same object earns its keep, stopping a second Postgres node from being drained while the first is still catching up, and CNPG still permits evicting replicas. Set true or false to override the choice; true on a single instance is the configuration that blocks drains, so pick it only if a Postgres restart is genuinely worse than a stuck node upgrade. This field needs CloudNativePG 1.23 or later, which is where spec.enablePDB was added. On anything older the API server prunes it as an unknown field, so the setting is accepted without complaint, the operator carries on creating the budget, and the drain still hangs; nothing in the plan or the applied Cluster reports that the value went nowhere. Every supported CNPG minor is well past 1.23, but check with `kubectl get deployment -n cnpg-system -o jsonpath='{..image}'` if the cluster has been running a while. Only used when postgres_backend = \"cnpg\"."
  type        = bool
  default     = null
}

variable "cnpg_backup_acknowledged" {
  description = "Records that you have decided how this database is backed up. Null by default, and read by nothing: it renders no value and changes no manifest. With postgres_backend = \"cnpg\" and neither cnpg_backup nor cnpg_plugins set, the deployment has no backups and its only copy of every workflow, credential and execution is one PVC, so the module warns (a non-blocking check, never a plan failure) at plan time. Configuring either input silences the warning by fixing what it is about. Setting this to true or false silences it by saying the trade was deliberate, which it often is: a scratch cluster where losing the database costs nothing, or a deployment whose volumes are snapshotted by something outside this module and therefore invisible to it. The value itself carries no meaning, only that one was set."
  type        = bool
  default     = null
}

variable "cnpg_backup" {
  description = "The CloudNativePG Cluster's `spec.backup`, passed through verbatim. Null (the default) writes no backup stanza, which is what this module has always produced: a database whose only copy is its PVC, with `terraform destroy` and a StorageClass reclaim policy of Delete between you and every workflow, credential and execution it holds. Setting it turns on continuous WAL archiving to the object store you name, which is the half that gives point-in-time recovery. Note that a base backup still needs a `Backup` or `ScheduledBackup` custom resource, which is a separate object outside this module; docs/operations.md has a worked example of both halves. This is a passthrough rather than a typed input, deliberately and unlike every other input here, because the field's own shape has changed under CloudNativePG and a typed surface would have frozen one version of it. Terraform still checks the outer shape at plan, rejecting anything but null or a non-empty object; the trade is that contents the CNPG schema rejects surface only at apply, from the operator's webhook. Note the limit of what it reaches: CloudNativePG deprecated `spec.backup.barmanObjectStore` in 1.26 in favour of the Barman Cloud Plugin, and the plugin is configured through the Cluster's `spec.plugins`, which `cnpg_plugins` reaches, plus a separate `ObjectStore` resource that stays yours to create. The in-tree form this input writes still works on 1.26 and later, but only against an image that carries the Barman Cloud binaries, which today means the deprecated bare-tag `system` images: the minimal and standard images ship without them, the default image here is minimal, and a plan-time check warns about that pairing. A cluster that has moved to the plugin cannot be configured through here at all. Only used when postgres_backend = \"cnpg\"; on the external path it is silently inert, which a plan-time check warns about."
  type        = any
  default     = null

  validation {
    # An empty object is almost certainly a half-written config rather than an
    # intent, and it would render `backup: {}` into the spec for the operator
    # to reject with a message about a field nobody set. keys() is wrapped in
    # try() because the type is any: a list or a string would otherwise fail
    # with Terraform's generic type-mismatch error instead of this message.
    condition     = var.cnpg_backup == null ? true : try(length(keys(var.cnpg_backup)) > 0, false)
    error_message = "cnpg_backup must be null or a non-empty object. An empty object renders an empty backup stanza that the CloudNativePG webhook rejects, naming a field you did not write; a list or a string is rejected here rather than rendered, because keys() cannot be taken of one and the try() around it turns that into this message instead of Terraform's generic type mismatch."
  }
}

variable "cnpg_plugins" {
  description = "The CloudNativePG Cluster's `spec.plugins`, passed through verbatim: a list of CNPG-I plugin declarations, of which the Barman Cloud Plugin is the one this module documents (docs/operations.md has the worked example, including the `ObjectStore` resource the plugin reads, which stays yours to create alongside its credentials Secret). Null (the default) writes no plugins stanza. A passthrough for the same reason `cnpg_backup` is one: the plugin interface is where CloudNativePG's backup surface is actively moving, and a typed input would freeze one snapshot of it. The trade is the same too: Terraform checks only the outer shape at plan (null, or a non-empty list of entries that each carry a name), and contents the CNPG schema rejects surface only at apply, from the operator's webhook. The Barman Cloud Plugin needs CloudNativePG 1.26 or newer, and the plugin itself must be installed in the operator's namespace before any Cluster declares it; an operator too old to know `spec.plugins` prunes the field silently, the same failure shape cnpg_pdb_enabled documents. Do not declare a WAL-archiving plugin and a `cnpg_backup` carrying barmanObjectStore on the same cluster: both would claim the archive command, and which one wins is not yours to choose; a plan-time check warns about the combination. Only used when postgres_backend = \"cnpg\"; on the external path it is silently inert, which a plan-time check warns about."
  type        = any
  default     = null

  validation {
    # A tuple/list whose entries each carry the name the operator dispatches
    # on. Anything else is malformed at a level worth naming here rather than
    # leaving to Terraform's generic type mismatch. can(var.cnpg_plugins[0])
    # holds only for a non-empty sequence: indexing errors on a map, a string,
    # a lone object and the empty list alike, and an empty list would render
    # `plugins: []`, a stanza that claims plugins and names none. The alltrue
    # is wrapped in try() rather than can() because can() tests only that the
    # expression evaluates, which alltrue always does: an entry whose name is
    # "" must fail this as surely as an entry with no name at all. The
    # tostring() comparison holds only for an actual string, since Terraform's
    # == never converts across types: a bare number would satisfy a length
    # check and then render as a numeric name the CNPG schema rejects.
    condition     = var.cnpg_plugins == null ? true : can(var.cnpg_plugins[0]) && try(alltrue([for p in var.cnpg_plugins : p.name == tostring(p.name) && length(p.name) > 0]), false)
    error_message = "cnpg_plugins must be null or a non-empty list of objects that each carry a name (e.g. \"barman-cloud.cloudnative-pg.io\"). The name is what the operator dispatches on, so an entry without one reaches nothing."
  }
}

variable "cnpg_lan_expose" {
  description = "Expose the CloudNativePG read-write endpoint on a LoadBalancer address so clients outside the cluster (Grafana, a migration tool) can reach it without kubectl port-forward. Ignored when postgres_backend != \"cnpg\". Set enabled = false (the default) to skip. Requesting a specific address is allocator-specific: ip is rendered as the io.cilium/lb-ipam-ips annotation, which only Cilium LB-IPAM reads, so on MetalLB, kube-vip or a cloud controller set annotations instead with whatever key that allocator honours (metallb.universe.tf/loadBalancerIPs, kube-vip.io/loadbalancerIPs, and so on) and leave ip empty. Setting neither still creates the Service and lets the allocator pick an address. Nothing authenticates in front of this Service: PostgreSQL still demands its password, but the endpoint is reachable by anything on that network, so keep it on a trusted one."
  type = object({
    enabled      = optional(bool, false)
    ip           = optional(string, "")
    service_name = optional(string, "")
    annotations  = optional(map(string), {})
  })
  default  = {}
  nullable = false
}

variable "cnpg_database_name" {
  description = "Postgres database name CloudNativePG bootstraps for n8n. Only used when postgres_backend = \"cnpg\". Changing it on a live deployment does not rename anything: the operator bootstraps the database once, at cluster creation."
  type        = string
  default     = "n8n"
  nullable    = false

  validation {
    # Unquoted-identifier shape, because the module renders the value into
    # the Cluster CR and a connection string as is, never quoted.
    condition     = can(regex("^[A-Za-z_][A-Za-z0-9_$]*$", var.cnpg_database_name)) && length(var.cnpg_database_name) <= 63
    error_message = "cnpg_database_name must be a Postgres identifier: a letter or underscore followed by letters, digits, underscores or $, at most 63 characters. It is rendered unquoted, so anything else fails inside the operator's initdb rather than here."
  }
}

variable "cnpg_database_owner" {
  description = "Postgres role CNPG initdb creates as the database owner and that n8n connects as. Only used when postgres_backend = \"cnpg\"."
  type        = string
  default     = "n8n"
  nullable    = false

  validation {
    condition     = can(regex("^[A-Za-z_][A-Za-z0-9_$]*$", var.cnpg_database_owner)) && length(var.cnpg_database_owner) <= 63
    error_message = "cnpg_database_owner must be a Postgres identifier: a letter or underscore followed by letters, digits, underscores or $, at most 63 characters, the same rule cnpg_database_name enforces."
  }
}

variable "cnpg_max_connections" {
  description = "max_connections on the CNPG Postgres cluster. Only used when postgres_backend = \"cnpg\". The default of 200 is well above Postgres's own 100 because a queue-mode deployment's connection count is pod count times db_postgresdb_pool_size, and pod count belongs to an autoscaler. Every backend costs memory whether it is busy or not, so raising this is not free: it moves the wall to the next scale-up rather than removing it, which is what cnpg_pooler_enabled does instead. This value is also the budget cnpg_pooler_pool_size is validated against, so the two cannot drift."
  type        = number
  default     = 200
  nullable    = false

  validation {
    condition     = var.cnpg_max_connections == floor(var.cnpg_max_connections) && var.cnpg_max_connections >= 25 && var.cnpg_max_connections <= 262143
    error_message = "cnpg_max_connections must be a whole number between 25 and 262143. Below 25, Postgres's own superuser_reserved_connections and CNPG's instance manager leave too little for n8n to start reliably. Above 262143 is past what Postgres accepts for max_connections at all, and the value goes straight into the Cluster spec, so the instance refuses to start rather than the plan refusing the number. Long before either bound the limit stops being the useful lever: every backend costs memory whether it is busy or not, which is what cnpg_pooler_enabled exists to avoid needing."
  }
}

variable "postgres_connection_budget_check_enabled" {
  description = "Enables check.postgres_pool_size_fits_known_max_connections (postgres_cnpg.tf), an advisory plan-time warning (never a hard failure) comparing db_postgresdb_pool_size times the modeled main/worker/webhook-processor replica ceilings against max_connections. On the cnpg path that is cnpg_max_connections, since the module always sets it on the CNPG Cluster's postgresql.parameters; on the external path the module manages nothing on the server, so the comparison falls back to PostgreSQL's own stock default of 100. Off by default: the module's own default autoscaler ceilings already exceed that stock default, so this stays off until a caller has settled on both a database size (cnpg_max_connections, or the external server's own configuration) and replica ceilings and wants this advisory guard against a later regression. See postgres_cnpg.tf for the model's gaps: it does not subtract superuser_reserved_connections, does not see a max_connections a caller or operator set outside this module's cnpg_max_connections, and does not apply at all once cnpg_pooler_enabled fronts the cluster with a pooler."
  type        = bool
  default     = false
  nullable    = false
}

variable "cnpg_pooler_enabled" {
  description = "Whether to put a PgBouncer connection pooler in front of the CNPG cluster and point n8n at it instead of the rw Service. Only used when postgres_backend = \"cnpg\". Off by default: a pooler is a second thing to run, and a deployment that never scales its workers past a handful of pods does not need one. Turn it on when pod count starts to drive the connection budget. Each n8n pod holds db_postgresdb_pool_size connections, so a worker tier autoscaling to 16 alongside webhook processors can demand several hundred against a max_connections that is 100 or 200 by default; past that limit new pods fail to initialise their pool and CrashLoop rather than degrading. The pooler breaks that coupling: pods connect to PgBouncer, PgBouncer holds cnpg_pooler_pool_size real connections per instance, and pod count stops being a term in the arithmetic. Enabling this requires db_postgresdb_ssl_enabled = false, and the module refuses the combination at plan time: PgBouncer serves its clients in plaintext and encrypts its own leg to Postgres, so leaving TLS on has n8n negotiate against a listener that does not speak it."
  type        = bool
  default     = false
  nullable    = false

  validation {
    # The CNPG Pooler serves its clients in plaintext and terminates TLS on its
    # own upstream leg to Postgres. Leaving db_postgresdb_ssl_enabled true has
    # n8n try to negotiate TLS against a listener that does not speak it, and
    # the failure surfaces as a connection error with nothing naming the
    # pooler. Refuse the combination at plan time rather than at 3am.
    condition     = !var.cnpg_pooler_enabled || var.db_postgresdb_ssl_enabled == false
    error_message = "cnpg_pooler_enabled = true requires db_postgresdb_ssl_enabled = false: the CNPG Pooler serves clients in plaintext and encrypts its own connection to Postgres."
  }

  validation {
    condition     = !var.cnpg_pooler_enabled || var.postgres_backend == "cnpg"
    error_message = "cnpg_pooler_enabled = true requires postgres_backend = \"cnpg\": the Pooler is a CloudNativePG resource and attaches to the Cluster this module creates. For an external Postgres, point db_host at a pooler you run yourself."
  }
}

variable "cnpg_pooler_instances" {
  description = "PgBouncer replicas. Two by default so a pooler restart does not take the database path down with it. Note this does not make the database highly available: cnpg_instances governs that separately, and one Postgres behind two poolers still has one Postgres. Raising this multiplies the real connections Postgres sees, because each instance holds its own pool of cnpg_pooler_pool_size."
  type        = number
  default     = 2
  nullable    = false

  validation {
    condition     = var.cnpg_pooler_instances == floor(var.cnpg_pooler_instances) && var.cnpg_pooler_instances >= 1
    error_message = "cnpg_pooler_instances must be a whole number of at least 1."
  }
}

variable "cnpg_pooler_cpu_request" {
  description = "CPU request for each PgBouncer pooler pod (e.g. 100m). Only used when cnpg_pooler_enabled is true. Null (the default) renders no CPU request, the BestEffort scheduling this module has always produced. Counted into the capacity model (scaling.tf) only while set."
  type        = string
  default     = null

  validation {
    condition     = var.cnpg_pooler_cpu_request == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.cnpg_pooler_cpu_request))
    error_message = "cnpg_pooler_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"100m\"), or null. Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "cnpg_pooler_cpu_limit" {
  description = "CPU limit for each PgBouncer pooler pod (e.g. 500m). Only used when cnpg_pooler_enabled is true. Null (the default) renders no CPU limit."
  type        = string
  default     = null

  validation {
    condition     = var.cnpg_pooler_cpu_limit == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.cnpg_pooler_cpu_limit))
    error_message = "cnpg_pooler_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"500m\"), or null. Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "cnpg_pooler_memory_request" {
  description = "Memory request for each PgBouncer pooler pod (e.g. 128Mi). Only used when cnpg_pooler_enabled is true. Null (the default) renders no memory request."
  type        = string
  default     = null

  validation {
    condition     = var.cnpg_pooler_memory_request == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.cnpg_pooler_memory_request))
    error_message = "cnpg_pooler_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes), or null. \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "cnpg_pooler_memory_limit" {
  description = "Memory limit for each PgBouncer pooler pod (e.g. 256Mi). Only used when cnpg_pooler_enabled is true. Null (the default) renders no memory limit."
  type        = string
  default     = null

  validation {
    condition     = var.cnpg_pooler_memory_limit == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.cnpg_pooler_memory_limit))
    error_message = "cnpg_pooler_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes), or null. \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "cnpg_pooler_mode" {
  description = "PgBouncer pool mode. \"transaction\" (the default) returns the server connection after each transaction, which is the only mode that decouples client count from server connections and therefore the only one that solves the problem this pooler exists for. \"session\" holds a server connection for the life of the client session; because n8n's TypeORM pool is long-lived, that reproduces the original connection count and changes nothing. Transaction mode costs session-scoped state: server-side named prepared statements, LISTEN/NOTIFY, session-level advisory locks and SET. n8n in queue mode uses Redis for queueing and leader election rather than Postgres LISTEN, and node-postgres issues unnamed portals by default, so the usual paths are unaffected."
  type        = string
  default     = "transaction"
  nullable    = false

  validation {
    condition     = contains(["transaction", "session"], var.cnpg_pooler_mode)
    error_message = "cnpg_pooler_mode must be one of: transaction, session. PgBouncer also offers \"statement\", which forbids multi-statement transactions; n8n runs its TypeORM migrations in one, so that mode cannot boot the release and is not offered here."
  }
}

variable "cnpg_pooler_pool_size" {
  description = "Real Postgres connections each PgBouncer instance holds open, per user/database pair (PgBouncer's default_pool_size). This, multiplied by cnpg_pooler_instances, is what Postgres actually sees, and it replaces pod count as the number to check against max_connections. The default of 25 across 2 instances is 50 connections, comfortably inside the 100 a stock Postgres allows once superuser_reserved_connections is deducted."
  type        = number
  default     = 25
  nullable    = false

  validation {
    condition     = var.cnpg_pooler_pool_size == floor(var.cnpg_pooler_pool_size) && var.cnpg_pooler_pool_size >= 1
    error_message = "cnpg_pooler_pool_size must be a whole number of at least 1."
  }

  validation {
    # The pooler exists to keep pod count out of the connection budget, and it
    # does that by making cnpg_pooler_pool_size x cnpg_pooler_instances the
    # whole of what Postgres sees. That product is therefore the number to
    # check, and nothing else checks it: an otherwise valid plan can size the
    # pool past the Cluster's own limit and recreate the exhaustion the pooler
    # was added to remove, one hop upstream and harder to read.
    #
    # Three quarters of cnpg_max_connections rather than a literal, so the cap
    # follows the Cluster's own limit instead of restating it from another
    # file. At the default 200 that is 150, which leaves roughly 47 once
    # Postgres reserves 3 for superusers: enough for CNPG's instance manager on
    # each pod, streaming replication when cnpg_instances > 1, a metrics
    # scraper, and whatever maintenance connects through postgres_direct_host.
    #
    # Two numbers, and the one that matters is the worse one. Sized to the cap,
    # 200 - 150 leaves 50, or 47 once Postgres reserves 3 for superusers; at
    # the default pool of 25 x 2 it is 200 - 50 - 3 = 147. The validation has
    # to hold at the cap, so 47 is the figure it is chosen against. Measured
    # overhead on a single-instance cluster was 11-13, so even the worse number
    # is deliberately generous, and a caller who genuinely needs a larger pool
    # raises cnpg_max_connections and gets the headroom with it.
    condition     = !var.cnpg_pooler_enabled || var.cnpg_pooler_pool_size * var.cnpg_pooler_instances <= floor(var.cnpg_max_connections * 0.75)
    error_message = "cnpg_pooler_pool_size x cnpg_pooler_instances is what Postgres actually sees, and it must stay at or below three quarters of cnpg_max_connections. CNPG's own instance manager, replication and metrics connections come out of the rest, along with the 3 Postgres reserves for superusers. Lower the pool size or the instance count, or raise cnpg_max_connections."
  }
}

variable "cnpg_pooler_max_client_conn" {
  description = "Client connections each PgBouncer instance will accept (PgBouncer's max_client_conn). These are cheap, unlike server connections, so this should sit well above what any plausible scale-up asks for: pods x db_postgresdb_pool_size. Running out reproduces the exact failure the pooler was added to remove, with the queue moved one hop closer to the caller."
  type        = number
  default     = 500
  nullable    = false

  validation {
    condition     = var.cnpg_pooler_max_client_conn == floor(var.cnpg_pooler_max_client_conn) && var.cnpg_pooler_max_client_conn >= 1
    error_message = "cnpg_pooler_max_client_conn must be a whole number of at least 1."
  }
}

variable "cnpg_ready_timeout" {
  description = "Seconds the postgres_cnpg.tf readiness barrier (kubernetes_job_v1.cnpg_ready) polls the CloudNativePG Cluster's rw Service with pg_isready before giving up. Only used when postgres_backend = \"cnpg\". Independent of n8n_helm_timeout: this Job must complete before helm_release.n8n's own wait even starts, so raising n8n_helm_timeout alone cannot give a healthy but slow CNPG bootstrap (large WAL replay, cold storage, a busy cluster) more time here. Default 600 matches this module's original hardcoded 10-minute budget, so a deployment that leaves it unset behaves unchanged."
  type        = number
  default     = 600
  nullable    = false

  validation {
    condition     = var.cnpg_ready_timeout == floor(var.cnpg_ready_timeout) && var.cnpg_ready_timeout >= 60
    error_message = "cnpg_ready_timeout must be a whole number of at least 60 seconds, the same rule n8n_helm_timeout enforces."
  }
}

variable "db_host" {
  description = "External database host. Required when postgres_backend = 'external', ignored otherwise. Any PostgreSQL endpoint reachable from the cluster. Pointing this at a host that already runs an n8n deployment from this module shares the exact database and tables, not merely the server, which is the supported 'migrate to a new deployment, keep the same database' pattern (stop the old writer first, then cut over), not concurrent multi-tenant sharing, which this module does not support."
  type        = string
  default     = null

  validation {
    # On the cnpg path the module derives the Postgres host from the CNPG rw
    # Service DNS (local.k8s_pg_host in locals.tf); only the external path
    # needs the caller to supply one.
    condition     = var.postgres_backend != "external" || var.db_host != null
    error_message = "db_host is required when postgres_backend = \"external\"."
  }
}

variable "db_port" {
  description = "Port the external database listens on. External path only: on the cnpg path the operator's rw Service always listens on 5432. Defaults to the PostgreSQL default, so a caller running on it need not set this."
  type        = number
  default     = 5432
  nullable    = false

  validation {
    condition     = var.db_port == floor(var.db_port) && var.db_port >= 1 && var.db_port <= 65535
    error_message = "db_port must be a whole TCP port between 1 and 65535."
  }
}

variable "db_name" {
  description = "Database n8n connects to on the external server. External path only: the cnpg path bootstraps its database from cnpg_database_name, which this deliberately does not reuse: the two are different servers owned by different parties, and one input governing both made a variable documented as CNPG-only silently decide an external deployment's database. The default matches cnpg_database_name's, so the two paths behave alike until a caller needs otherwise."
  type        = string
  default     = "n8n"
  nullable    = false

  validation {
    condition     = length(var.db_name) > 0
    error_message = "db_name must not be empty; PostgreSQL has no unnamed database to fall back to."
  }
}

variable "db_user" {
  description = "Role n8n authenticates as against the external server, paired with db_password. External path only; the cnpg path uses cnpg_database_owner, the role CNPG's initdb creates. The module does not create this role: it must already exist and own db_name, or n8n's first migration fails on permissions rather than on connectivity."
  type        = string
  default     = "n8n"
  nullable    = false

  validation {
    condition     = length(var.db_user) > 0
    error_message = "db_user must not be empty; PostgreSQL requires a role name to authenticate."
  }
}

variable "db_password" {
  description = "Password for the external database specified by db_host. Required when postgres_backend = \"external\", unless db_password_secret_ref supplies it instead; see that variable, which owns the combined validation to avoid a validation dependency cycle between the two. Ignored on the cnpg path, where the operator generates the credentials into its own Secret."
  type        = string
  default     = null
  sensitive   = true

  # Scoped to the external path: on the cnpg path db_password is ignored, and
  # stays accepted. In infrastructure-only mode the module does not deploy the
  # workload that would read a Secret it wrote from this literal, so the value
  # would sit in state for nothing the module runs (n8n-io/terraform-aws-n8n#233).
  validation {
    condition     = var.create_n8n_workload ? true : (var.postgres_backend == "external" ? var.db_password == null : true)
    error_message = "db_password must be null when create_n8n_workload = false and postgres_backend = \"external\". In infrastructure-only mode the module does not deploy n8n, so a literal password would be stored in Terraform state and used by nothing it runs. Create the Secret yourself and point db_password_secret_ref at it. See docs/infrastructure-only.md."
  }
}

variable "db_password_secret_ref" {
  description = "Existing Kubernetes Secret carrying the external database password, instead of supplying the value through db_password. name is the Secret's name in var.k8s_namespace; key defaults to \"password\", matching the chart's database.passwordSecret.key default. External-database path only: on the cnpg path CloudNativePG owns the credentials outright. Setting this gates kubernetes_secret.n8n_db to zero and points the chart's database.passwordSecret at your Secret instead. Setting it alongside db_password is rejected at plan time, and so is setting neither on the external path; both checks live here rather than split across the two variables, which would form a validation dependency cycle. The module does not verify that the named Secret exists or carries this key: a typo surfaces only as a pod stuck in CreateContainerConfigError, not as a Terraform error, because reading the Secret to check would put the password back into Terraform state, which defeats the reason this input exists."
  type = object({
    name = string
    key  = optional(string)
  })
  default = null

  validation {
    condition     = var.db_password_secret_ref == null || var.db_password == null
    error_message = "Both db_password and db_password_secret_ref are set. Only one may supply the database password: remove db_password to consume the referenced Secret, or remove db_password_secret_ref to keep passing the value directly."
  }

  validation {
    # On the cnpg path the CNPG operator writes the app-user credentials into
    # "<cluster>-app" (locals.tf), so neither db_password nor
    # db_password_secret_ref is required from the caller.
    condition     = var.postgres_backend != "external" || var.db_password_secret_ref != null || var.db_password != null
    error_message = "db_password or db_password_secret_ref is required when postgres_backend = \"external\"."
  }
}

variable "db_postgresdb_pool_size" {
  description = "Number of TypeORM connection pool slots per n8n pod. Each pod holds this many persistent PostgreSQL connections. Rule of thumb: pool_size >= worker_concurrency / 4. With PgBouncer in transaction mode a lower value (5) is sufficient; without PgBouncer use a value matching concurrency (10-20). Multiply it by the modeled main/worker/webhook-processor replica ceiling to budget against the database's (or CNPG PgBouncer Pooler's) own maximum-connection limit; postgres_connection_budget_check_enabled turns on check.postgres_pool_size_fits_known_max_connections (postgres_cnpg.tf), which does that arithmetic at plan time."
  type        = number
  default     = 10

  validation {
    condition     = var.db_postgresdb_pool_size == floor(var.db_postgresdb_pool_size) && var.db_postgresdb_pool_size >= 1
    error_message = "db_postgresdb_pool_size must be a whole number of at least 1. It counts connection slots, and a fraction of a connection is not a smaller pool."
  }
}

variable "db_postgresdb_connection_timeout_ms" {
  description = <<-EOT
    Milliseconds pg-pool allows for establishing a PostgreSQL connection or
    waiting for the per-process pool to free a slot
    (DB_POSTGRESDB_CONNECTION_TIMEOUT). Leave null for n8n's own default of
    20000. Zero disables pg-pool's acquisition timeout. Neither the chart nor
    n8n_extra_env can set this: the chart has no values path for it and DB_
    is a module-managed prefix.

    This also applies to the database monitor's pool.connect() call. The
    monitor separately races that call against DB_PING_TIMEOUT_MS, so the two
    settings are configured separately but are not runtime-independent. The
    effective health-check acquisition deadline is whichever timeout fires
    first.

    Raising this is not a fix for pool saturation, only a postponement of the
    same failure. Size db_postgresdb_pool_size from measured concurrent
    database operations and pool-wait time, and verify that the aggregate
    maximum across main, worker and webhook-processor replicas fits the
    database's (or CNPG PgBouncer Pooler's) connection budget. Exposed here
    because the knob governing the failure should be settable, including
    downward for fail-fast behaviour.
  EOT
  type        = number
  default     = null

  validation {
    condition = var.db_postgresdb_connection_timeout_ms == null ? true : (
      var.db_postgresdb_connection_timeout_ms >= 0 &&
      var.db_postgresdb_connection_timeout_ms <= 2147483647
    )
    error_message = "db_postgresdb_connection_timeout_ms must be between 0 and 2147483647 milliseconds, or null to use n8n's own default of 20000. Zero disables the pg-pool acquisition timeout. Values above 2147483647 overflow Node.js's timer and are reduced to 1 millisecond."
  }

  validation {
    condition     = var.db_postgresdb_connection_timeout_ms == null ? true : var.db_postgresdb_connection_timeout_ms == floor(var.db_postgresdb_connection_timeout_ms)
    error_message = "db_postgresdb_connection_timeout_ms must be a whole number of milliseconds, or null to use n8n's own default of 20000."
  }
}

variable "db_ping_timeout_ms" {
  description = <<-EOT
    Milliseconds n8n allows for its database health-check ping before
    declaring the connection down (DB_PING_TIMEOUT_MS). Leave null for n8n's
    own default of 5000. Neither the chart nor n8n_extra_env can set this: the
    chart has no values path for it and DB_ is a module-managed prefix, so
    this variable is the only way to reach it.

    Raise this when pods return 503s under load while the database itself is
    idle. n8n's ping acquires a connection from the SAME pool that serves
    request traffic (pool.connect() in db-connection-monitor.ts, raced
    against this timeout), so a pool saturated by ordinary load makes the
    ping time out even though the database is perfectly healthy. One
    timed-out ping sets connectionState.connected = false, and a global
    middleware then answers every request to that pod with a 503, creating no
    execution row and writing no log line at the failure site.

    This ping calls pool.connect(), so it is also subject to
    db_postgresdb_connection_timeout_ms when that timeout fires first.
    Raising only this value above the connection timeout does not extend the
    health check's acquisition deadline.

    Size the pool from measured concurrent database operations and pool-wait
    time, while keeping aggregate capacity across all replicas within the
    database's (or CNPG PgBouncer Pooler's) connection budget. Raise this
    timeout when the queue cannot be removed, or as defence in depth: it
    costs a slower reaction to a genuinely dead database, which is a far
    cheaper failure than silently returning 503 for live traffic.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.db_ping_timeout_ms == null ? true : var.db_ping_timeout_ms > 0
    error_message = "db_ping_timeout_ms must be greater than 0 milliseconds, or null to use n8n's own default of 5000."
  }
}

variable "db_ping_interval_seconds" {
  description = <<-EOT
    Seconds between n8n's database health-check pings
    (DB_PING_INTERVAL_SECONDS). Leave null for n8n's own default of 2.
    Unsettable through the chart or n8n_extra_env, see db_ping_timeout_ms.

    Each ping consumes a connection from the same pool that serves request
    traffic, so on a saturated pool a shorter interval adds contention to the
    resource already under pressure. Lengthening it reduces that contention
    at the cost of slower detection of a genuinely lost connection.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.db_ping_interval_seconds == null ? true : var.db_ping_interval_seconds > 0
    error_message = "db_ping_interval_seconds must be greater than 0 seconds, or null to use n8n's own default of 2."
  }
}

variable "db_postgresdb_ssl_enabled" {
  description = "Whether n8n connects to the database over TLS. True (the default) negotiates TLS; it does not by itself verify the server certificate, see db_postgresdb_ssl_reject_unauthorized for that. Set false when n8n connects through a connection pooler (e.g. PgBouncer) that terminates TLS on its own upstream leg. Rendered explicitly either way rather than omitted, so the deployed value states the choice instead of falling back to n8n's own default."
  type        = bool
  default     = true
}

variable "db_postgresdb_ssl_reject_unauthorized" {
  description = "Whether n8n validates the database server's TLS certificate against a trusted CA, instead of only encrypting the connection. Maps to DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED. Defaults to false, preserving this module's original behavior: the CNPG path's certificate is signed by the operator's own per-cluster CA (a Secret named \"n8n-pg-ca\" this module does not read), which Node.js has no reason to trust by default, and an external Postgres's issuing CA is whatever the caller's own server uses. Set true to verify; supply db_postgresdb_ssl_ca_pem with the issuing CA unless the pod image's own trust store already carries it (for example a publicly trusted CA on the external path). Both backends connect by a stable DNS name (the CNPG rw Service's cluster-internal FQDN, or db_host), so hostname verification is not blocked by design the way it is for a cloud database reached only by private IP. Ignored when db_postgresdb_ssl_enabled = false, and moot alongside cnpg_pooler_enabled = true, which already requires db_postgresdb_ssl_enabled = false."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing x = null in a module block
  # would propagate null into the conditional below rather than falling back
  # to false, and Terraform rejects a null condition outright ("condition
  # value must be a boolean"). See AGENTS.md on nullable.
  nullable = false
}

variable "db_postgresdb_ssl_ca_pem" {
  description = "PEM-encoded CA certificate bundle n8n trusts for the database TLS connection, covering both the CNPG path and the external db_host path. When set while db_postgresdb_ssl_enabled is true, the module passes it, with surrounding whitespace trimmed, to the n8n Helm chart's database.ssl.ca value. The chart renders it into the shared env ConfigMap its containers load with envFrom, as DB_POSTGRESDB_SSL_CA for the main, worker, and webhook-processor pods, so a Helm rollback restores the previous CA and a CA change rolls the pods through the chart's checksum/config annotation. For the CNPG path, extract the operator-issued CA with `kubectl get secret n8n-pg-ca -n <namespace> -o jsonpath='{.data.ca\\.crt}'`, base64-decode the result, after the Cluster exists; this module does not read that Secret itself (cluster state is attested by input, never detected by data source). For the external path, supply the bundle your Postgres server's certificate chains to. Setting this while db_postgresdb_ssl_reject_unauthorized is false still delivers the CA to n8n, which never uses it for verification in that case; a non-blocking check in n8n.tf warns about that combination. See docs/postgresql-tls.md."
  type        = string
  default     = null

  # Requires PEM certificate framing rather than only rejecting an empty
  # string: a non-empty value that is not actually PEM-encoded (e.g. a DER
  # blob, a truncated download, or plain text) would otherwise pass unnoticed
  # and only surface as a connection failure once n8n tried to parse it. (?s)
  # makes "." match newlines so a multi-certificate bundle still matches end
  # to end; this does not parse the certificate itself, only its framing.
  validation {
    condition     = var.db_postgresdb_ssl_ca_pem == null ? true : can(regex("(?s)^\\s*-----BEGIN CERTIFICATE-----.*-----END CERTIFICATE-----\\s*$", var.db_postgresdb_ssl_ca_pem))
    error_message = "db_postgresdb_ssl_ca_pem must be null or a PEM-encoded CA bundle (containing -----BEGIN CERTIFICATE----- / -----END CERTIFICATE----- delimiters)."
  }

  # The chart passes database.ssl.ca to every n8n container as the
  # environment variable DB_POSTGRESDB_SSL_CA (chart 2.0.0, templates/_env.tpl,
  # via the env ConfigMap loaded with envFrom). Linux caps a single environment string,
  # "NAME=value" plus its terminating NUL, at 32 pages (MAX_ARG_STRLEN), which
  # is 131072 bytes with 4 KiB pages. Above that the container fails to start
  # with "argument list too long". 131072 minus "DB_POSTGRESDB_SSL_CA=" (21)
  # minus the NUL leaves 131050, the boundary measured on the AWS sibling.
  # Larger pages only raise the kernel limit, so this never accepts a value
  # that fails to start. On a node with larger pages it can reject a value
  # that would work there.
  #
  # The limit is in bytes, and length() counts grapheme clusters: a multibyte
  # character counts once, and so does a CRLF pair, so length() under-counts
  # a bundle saved with Windows line endings. base64encode() encodes the
  # string's UTF-8 bytes, so its length (always a multiple of 4) / 4 * 3,
  # minus the "=" padding, is the exact byte count. It is written out in the
  # condition and again in the message because a local derived from this
  # variable would form a cycle with its own validation.
  #
  # Together with the framing rule above, this is all the module checks. It
  # does not restrict the characters inside the bundle and does not parse the
  # certificates; n8n does that when it connects.
  #
  # Measures the trimmed value, which is what reaches the chart
  # (local.postgres_ssl_ca_values). Not gated on db_postgresdb_ssl_enabled
  # or db_postgresdb_ssl_reject_unauthorized: a bundle this large can never
  # work, so it fails now rather than in the apply that turns verification on.
  validation {
    condition = var.db_postgresdb_ssl_ca_pem == null ? true : (
      length(base64encode(trimspace(var.db_postgresdb_ssl_ca_pem))) / 4 * 3 -
      length(regex("=*$", base64encode(trimspace(var.db_postgresdb_ssl_ca_pem)))) <= 131050
    )
    error_message = "db_postgresdb_ssl_ca_pem is ${var.db_postgresdb_ssl_ca_pem == null ? 0 : length(base64encode(trimspace(var.db_postgresdb_ssl_ca_pem))) / 4 * 3 - length(regex("=*$", base64encode(trimspace(var.db_postgresdb_ssl_ca_pem))))} bytes in UTF-8 after trimming (CRLF line endings count two bytes each), but may be at most 131050: the chart passes it to each n8n container as an environment variable, and Linux refuses to start a container with a larger one."
  }
}

# ── Redis / queue ─────────────────────────────────────────────────────────────

variable "redis_backend" {
  description = "Which Redis-wire-compatible backend n8n uses for the Bull queue. \"valkey\" (the default) deploys the valkey-io/valkey-helm chart in-cluster (redis_valkey.tf). Valkey rather than Redis because Redis Ltd relicensed Redis at 7.4 under RSALv2/SSPLv1; Valkey is the Linux Foundation fork that stayed BSD and speaks the same wire protocol n8n's Bull queue uses. \"external\" is the bring-your-own path: no module-managed backend, caller supplies redis_host."
  type        = string
  default     = "valkey"
  nullable    = false

  validation {
    condition     = contains(["valkey", "external"], var.redis_backend)
    error_message = "redis_backend must be one of: valkey, external."
  }
}

variable "valkey_helm_timeout" {
  description = "Seconds Terraform waits for the Valkey Helm release to converge. Only used when redis_backend = \"valkey\". The default matches n8n_helm_timeout's; raise it on storage where the Valkey PVC binds slowly, which is the path that has actually exceeded it (a WaitForFirstConsumer class with no provisioner leaves the PVC Pending into the timeout)."
  type        = number
  default     = 600
  nullable    = false

  validation {
    condition     = var.valkey_helm_timeout == floor(var.valkey_helm_timeout) && var.valkey_helm_timeout >= 60
    error_message = "valkey_helm_timeout must be a whole number of at least 60 seconds, the same rule n8n_helm_timeout enforces."
  }
}

variable "valkey_storage_size" {
  description = "PVC size for the Valkey standalone instance. Only used when redis_backend = \"valkey\"."
  type        = string
  default     = "8Gi"
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.valkey_storage_size))
    error_message = "valkey_storage_size must be a Kubernetes quantity such as \"8Gi\", the same rule cnpg_storage_size enforces."
  }
}

variable "valkey_storage_class" {
  description = "StorageClass for the Valkey PVC. Empty string uses the cluster default. Only used when redis_backend = \"valkey\"."
  type        = string
  default     = ""
  nullable    = false
}

variable "valkey_cpu_request" {
  description = "CPU request for the Valkey pod (e.g. 250m). Only used when redis_backend = \"valkey\". Null (the default) renders no CPU request, the BestEffort scheduling this module has always produced. Counted into the capacity model (scaling.tf) only while set."
  type        = string
  default     = null

  validation {
    condition     = var.valkey_cpu_request == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.valkey_cpu_request))
    error_message = "valkey_cpu_request must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"250m\"), or null. Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "valkey_cpu_limit" {
  description = "CPU limit for the Valkey pod (e.g. 1000m). Only used when redis_backend = \"valkey\". Null (the default) renders no CPU limit."
  type        = string
  default     = null

  validation {
    condition     = var.valkey_cpu_limit == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?m?$", var.valkey_cpu_limit))
    error_message = "valkey_cpu_limit must be a CPU quantity: a plain number of cores (\"1\", \"0.5\") or millicores with an m suffix (\"1000m\"), or null. Memory suffixes (Mi, Gi), units (\"1 core\"), and whitespace are not accepted."
  }
}

variable "valkey_memory_request" {
  description = "Memory request for the Valkey pod (e.g. 256Mi). Only used when redis_backend = \"valkey\". Null (the default) renders no memory request."
  type        = string
  default     = null

  validation {
    condition     = var.valkey_memory_request == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.valkey_memory_request))
    error_message = "valkey_memory_request must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes), or null. \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "valkey_memory_limit" {
  description = "Memory limit for the Valkey pod (e.g. 1Gi). Only used when redis_backend = \"valkey\". Null (the default) renders no memory limit. If you set valkey_append_only_enabled too, size the limit well above the request: an AOF rewrite forks the process and copy-on-write can briefly approach double the resident set, and an OOMKill during the rewrite is exactly the data-loss window the AOF exists to close."
  type        = string
  default     = null

  validation {
    condition     = var.valkey_memory_limit == null ? true : can(regex("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|k|M|G|T)?$", var.valkey_memory_limit))
    error_message = "valkey_memory_limit must be a memory quantity: a number with an optional Kubernetes suffix (\"512Mi\", \"2Gi\", \"1G\", or plain bytes), or null. \"GB\"/\"MB\", whitespace, and CPU-style m suffixes are not accepted. Prefer the binary suffixes (Mi, Gi): 2G is 2,000,000,000 bytes while 2Gi is 2,147,483,648."
  }
}

variable "valkey_append_only_enabled" {
  description = "Turn on Valkey's append-only file so the Bull queue survives a crash. Only used when redis_backend = \"valkey\". The chart's generated config carries no persistence directives, so the server runs on its built-in defaults: RDB snapshots only, taken as rarely as once an hour under light write load. A crash or OOM kill between snapshots silently loses every job accepted since the last one, from both ends: the webhook already answered 200 and no worker will ever see the work. False (the default) renders no persistence directives, which is the chart's own behavior unchanged. True appends appendonly yes with appendfsync everysec to the rendered valkey.conf, bounding the loss window to about one second of writes at the cost of AOF files on the same PVC the snapshots use. Off by default because the write-amplification tradeoff has no pre-existing promise to keep; turn it on for any deployment where losing an hour of accepted jobs is not acceptable."
  type        = bool
  default     = false
  nullable    = false
}

variable "valkey_password_rotation_roll_enabled" {
  description = "Turn on a checksum/valkey-password pod annotation on both the n8n release and the Valkey release, so rotating random_password.valkey_default rolls every pod that holds the credential in one apply. Only used when redis_backend = \"valkey\". Without it, rotating the generated password updates the Secret and restarts nothing: n8n pods resolve the password from a secretKeyRef once at start and Valkey loads it into users.acl once at start, so every pod keeps the old credential until something unrelated restarts it, and then meets whichever generation the other side happens to be running. False (the default) renders no checksum annotation on either release, which is this module's existing behavior: the chart's generated podAnnotations is otherwise empty on the Valkey release, and only the extra-CA checksum, if any, reaches the n8n release. Turning this on is a one-time cost as well as an ongoing one: the annotation reaching the pod template for the first time is itself a pod-template change, so the apply that enables it rolls Valkey (via deploymentStrategy = Recreate, a brief full outage since the standalone PVC is ReadWriteOnce and the chart's own replicas cannot overlap it) and every n8n pod once, before any password has actually rotated. Enable it deliberately, not as a side effect of taking a module upgrade, and expect that one apply to interrupt the queue briefly."
  type        = bool
  default     = false
  nullable    = false
}

variable "metrics_lan_expose" {
  description = "Expose the n8n main pod's HTTP port (5678) on a LoadBalancer address so a Prometheus outside the cluster can scrape /metrics without k8s-API-proxy setup. Requires n8n_metrics_enabled = true for /metrics to serve anything useful. Note what is actually exposed: n8n serves metrics on its ordinary HTTP port, the same one the editor and the REST API answer on, so this Service publishes the whole application to that network and not only the metrics path. There is no way to expose one path here, because the split would have to happen in an HTTP proxy and a Service routes by port. Requesting a specific address is allocator-specific, exactly as for cnpg_lan_expose: ip renders the io.cilium/lb-ipam-ips annotation that only Cilium LB-IPAM reads, and annotations carries whatever key another allocator honours. Both the metrics endpoint and the editor behind it are unauthenticated at this layer, so this belongs on a trusted network or not at all."
  # ponytail: this reads like an Observability input, but it lives here next to
  # cnpg_lan_expose, its structural twin, so the two LAN-exposure objects
  # can be compared without jumping banners.
  type = object({
    enabled      = optional(bool, false)
    ip           = optional(string, "")
    service_name = optional(string, "")
    annotations  = optional(map(string), {})
  })
  default  = {}
  nullable = false
}

variable "n8n_redis_timeout_threshold" {
  description = "Milliseconds n8n keeps trying to reach Redis before it gives up and exits the process, wired to QUEUE_BULL_REDIS_TIMEOUT_THRESHOLD. Leave null (the default) to use the chart's 10000, which is n8n's own default. Raise it if you would rather n8n rode out a brief queue outage than restarted: a failover on an external endpoint, or a Valkey pod reschedule. Pick the value deliberately, because the budget is coarser than it looks: n8n does not set ioredis's connectTimeout, so it stays at 10s, and a connect to an endpoint that is up but not serving hangs for that full 10s before failing. Each failed attempt against that kind of endpoint therefore spends about 11.1s of this budget, making the theoretical effective values roughly 11.1s, 33.2s and 66.4s for settings of 10s, 30s and 60s against an endpoint that hangs rather than refuses. A live test against a different failure mode, a deleted Valkey pod, measured a faster cycle than that formula predicts: a connection to a pod that is simply gone fails immediately rather than hanging out the 10s connectTimeout, so each attempt there costs far less than 11.1s and the theoretical ceiling overstates what the setting actually buys. 30000 was measured failing against a 25 second outage of that kind, well short of the formula's 33.2s; 60000 survived every case measured, with about 20 seconds of headroom against a 48 second one. That is a small number of observed events, so treat the 60000 result as a good default rather than a guarantee, and treat the formula above as an upper bound that only holds against a hung, unresponsive endpoint, not a vanished one. With this module's default backend (a single-replica Valkey, redis_backend = \"valkey\"), there is no standby to fail over to: at the default (null, effectively 10000) n8n exits after about 11 seconds of Redis unavailability. A live test that deleted the Valkey pod measured 31 seconds for it to come back, during which every n8n pod crashed on Redis loss, producing about 45 seconds of webhook failures before the deployment self-recovered. Setting this to 60000 rides out an outage of that length (see the measurements above: 30000 failed a 25-second outage, 60000 survived a 48-second one). The default stays null deliberately: raising it module-wide means a real, longer outage leaves pods retrying against a dead endpoint instead of restarting, which is a worse failure mode for callers who never hit the single-replica-Valkey case this note describes."
  type        = number
  default     = null

  # Below about 2s a single connect timeout (10s, see above) blows the entire
  # budget before ioredis has re-resolved DNS even once, so the process exits on
  # any blip rather than reconnecting. The upper bound is a typo guard: values
  # this large mean a genuinely dead Redis goes unnoticed for many minutes.
  validation {
    condition     = var.n8n_redis_timeout_threshold == null || try(var.n8n_redis_timeout_threshold >= 2000 && var.n8n_redis_timeout_threshold <= 600000, false)
    error_message = "n8n_redis_timeout_threshold must be between 2000 and 600000 milliseconds, or null to leave the chart default (10000) in place."
  }

  validation {
    condition     = var.n8n_redis_timeout_threshold == null || try(var.n8n_redis_timeout_threshold == floor(var.n8n_redis_timeout_threshold), false)
    error_message = "n8n_redis_timeout_threshold must be a whole number of milliseconds."
  }
}

variable "redis_transit_encryption_enabled" {
  description = "Declares that the Redis endpoint at redis_host speaks TLS, and configures n8n and the KEDA scaler accordingly. External path only: this is an assertion about an endpoint the module does not manage, not something it provisions: setting it against a plaintext endpoint is a connection failure rather than a security hole, and leaving it false against a TLS-only endpoint fails the same way in reverse. The module generates no credential for a Redis it does not own; supply one via redis_auth_token or redis_auth_token_secret_ref if the endpoint requires AUTH. Worker queue-depth autoscaling picks up TLS, and the AUTH token when active, through KEDA's Redis trigger."
  type        = bool
  default     = false

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise propagate null into local.redis_tls_active and the other
  # boolean expressions in locals.tf that key off this variable, and die with
  # an opaque "Invalid value for operand". See AGENTS.md on nullable.
  nullable = false
}

variable "redis_host" {
  description = "Redis-compatible endpoint n8n and KEDA connect to. Required when redis_backend = 'external', ignored otherwise; on the valkey path the module derives the in-cluster Service DNS name. Must be reachable from the cluster on redis_port. AUTH (redis_auth_token / redis_auth_token_secret_ref) and TLS (redis_transit_encryption_enabled) are both optional, matching what the endpoint actually requires: leave them unset if it accepts unauthenticated, non-TLS connections. For a replicated endpoint, use the name that follows the primary across a failover rather than a node address."
  type        = string
  default     = null

  # Blank is rejected as well as null. An empty string satisfies "is set" but
  # reaches n8n and KEDA as an empty host, so the apply succeeds and the queue
  # has nowhere to connect: the same succeeds-then-fails-at-runtime shape the
  # check blocks in redis.tf exist to prevent.
  #
  # Written as nested ternaries rather than `||` and `&&` per AGENTS.md's
  # consistency rule for guard-style conditions: the null test gates the blank
  # test structurally (trimspace(null) is a hard error) rather than relying on
  # short-circuit evaluation.
  validation {
    # On the valkey path the module derives the Redis host from the Valkey
    # Service DNS (local.k8s_redis_host in locals.tf) rather than reading
    # var.redis_host, so only the external path needs one supplied.
    condition = var.redis_backend != "external" ? true : (
      var.redis_host != null ? trimspace(var.redis_host) != "" : false
    )
    error_message = "redis_host is required, and must not be blank, when redis_backend = \"external\"."
  }

  # A padded host such as " redis.internal.example.com " survives the blank test
  # above, because that one only inspects the trimmed value. The module consumes
  # the RAW value: local.redis_host feeds n8n's host field and is interpolated
  # into KEDA's "${local.redis_host}:${local.redis_port}", so the padding is
  # emitted literally and the address never resolves. Rejected rather than
  # trimmed in locals.tf, so that the value the caller sets is the value that
  # gets deployed and a stray space is corrected at its source instead of being
  # silently swallowed. Split from the blank test rather than folded into it so
  # the two mistakes get their own error message.
  #
  # null passes here; the validation above owns that case.
  validation {
    condition     = var.redis_host != null ? var.redis_host == trimspace(var.redis_host) : true
    error_message = "redis_host must not have leading or trailing whitespace, because the module wires it into n8n and KEDA verbatim."
  }
}

variable "redis_port" {
  description = "Port of the external Redis specified by redis_host. Ignored when redis_backend = \"valkey\", where the in-cluster Service listens on 6379."
  type        = number
  default     = 6379

  # null is not meaningful here: a caller writing `x = null` in a module block
  # would otherwise reach `null >= 1` in the validation below and die with an
  # opaque comparison error instead of a clean message. See AGENTS.md.
  nullable = false

  validation {
    condition     = var.redis_port >= 1 && var.redis_port <= 65535
    error_message = "redis_port must be a TCP port between 1 and 65535."
  }

  validation {
    condition     = var.redis_port == floor(var.redis_port)
    error_message = "redis_port must be a whole number."
  }
}

variable "redis_auth_token" {
  description = "AUTH token for an external Redis supplied via redis_host. Optional: leave null if that endpoint accepts unauthenticated connections, or supply the token through redis_auth_token_secret_ref instead. Ignored on the valkey path, where the chart manages its own credential. Wired to n8n and KEDA as a Kubernetes Secret referenced by name (QUEUE_BULL_REDIS_PASSWORD), never inlined into the Helm release values or the KEDA ScaledObject manifest."
  type        = string
  sensitive   = true
  default     = null

  # Scoped to the external path, like db_password above. Ignored on the valkey
  # path, which stays accepted.
  validation {
    condition     = var.create_n8n_workload ? true : (var.redis_backend == "external" ? var.redis_auth_token == null : true)
    error_message = "redis_auth_token must be null when create_n8n_workload = false and redis_backend = \"external\". In infrastructure-only mode the module does not deploy n8n, so a literal token would be stored in Terraform state and used by nothing it runs. Create the Secret yourself and point redis_auth_token_secret_ref at it. Pods read the token at start, so restart them after you rotate it. See docs/infrastructure-only.md."
  }
}

variable "redis_auth_token_secret_ref" {
  description = "Existing Kubernetes Secret carrying the external Redis AUTH token, instead of supplying the value through redis_auth_token. name is the Secret's name in var.k8s_namespace; key defaults to \"password\", matching the chart's redis.passwordSecret.key default. External path only, and optional there exactly as redis_auth_token is: leave both null if the endpoint accepts unauthenticated connections. Points the chart's redis.passwordSecret, and KEDA's queue-depth trigger, at your Secret. Because the module never reads the value inside it, it cannot roll the pods when that value changes; rolling them after you rotate the Secret's contents is your responsibility. Setting this alongside redis_auth_token is rejected at plan time. The module does not verify that the named Secret exists or carries this key."
  type = object({
    name = string
    key  = optional(string)
  })
  default = null

  validation {
    condition     = var.redis_auth_token_secret_ref == null || var.redis_auth_token == null
    error_message = "Both redis_auth_token and redis_auth_token_secret_ref are set. Only one may supply the Redis AUTH token: remove redis_auth_token to consume the referenced Secret, or remove redis_auth_token_secret_ref to keep passing the value directly."
  }
}

variable "redis_username" {
  description = "ACL username for an external Redis supplied via redis_host. Leave null (the default) and both n8n and KEDA authenticate as Redis's default user, which is what most self-hosted setups use. Set it when the endpoint authenticates against a named Redis 6+ ACL user, in which case redis_auth_token carries that user's password. Reaches n8n as QUEUE_BULL_REDIS_USERNAME (n8n's own config marks it \"Redis 6.0 or higher required\") and reaches the KEDA worker trigger as the redis scaler's username field, so autoscaling authenticates as the same user n8n does. A username is not treated as a secret the way the token is: it is a plain value in the release and in the ScaledObject, which is also what lets KEDA read it without resolving anything. The ACL user must be able to run the commands BullMQ uses against the bull:* keyspace, and must be able to run LLEN on bull:jobs:wait and bull:jobs:active for autoscaling to work; an ACL that authenticates but cannot read those keys leaves the scaler reporting `<unknown>` and the worker count frozen."
  type        = string
  default     = null

  # Blank is rejected as well as null, for the same reason redis_host rejects it:
  # an empty string satisfies "is set" and then reaches n8n and KEDA as an empty
  # username, which authenticates as nobody. Nested ternaries rather than `&&`,
  # per AGENTS.md's consistency rule for guard-style conditions: the null test
  # gates the blank test structurally (trimspace(null) is a hard error) rather
  # than relying on short-circuit evaluation.
  validation {
    condition     = var.redis_username != null ? trimspace(var.redis_username) != "" : true
    error_message = "redis_username must not be blank. Leave it null to authenticate as Redis's default user."
  }

  # Redis ACL usernames cannot contain whitespace, so any is a copy-paste
  # artifact rather than a name. Rejected rather than trimmed, so the value the
  # caller sets is the value that gets deployed.
  validation {
    condition     = var.redis_username != null ? can(regex("^[^[:space:]]+$", var.redis_username)) : true
    error_message = "redis_username must not contain whitespace: Redis ACL usernames cannot, and the module wires this value into n8n and KEDA verbatim."
  }
}

variable "redis_key_prefix" {
  description = "Prefix for every Redis key this n8n deployment uses: both n8n's own key prefix (N8N_REDIS_KEY_PREFIX, n8n's default 'n8n') and the Bull queue's prefix (QUEUE_BULL_PREFIX, n8n's default 'bull'), which this module sets together so one input keeps them in sync. Leave null (the default) to keep n8n's own defaults. Set it to a value unique per deployment whenever two or more n8n deployments share ONE Redis endpoint, which the module cannot detect or prevent: without distinct prefixes, n8n's scaling-mode pub/sub command channel (`<prefix>:n8n.commands`) is not scoped per deployment, so one deployment's workflow-activation broadcast reaches every other deployment on that endpoint, each of which looks the workflow up in its own database, fails, and publishes an error back onto the same shared channel. Confirmed live, not theoretical. An in-cluster Valkey release is already dedicated to one deployment, so this has nothing to fix there. Also updates the KEDA ScaledObject's listName metadata to `<prefix>:jobs:wait` / `<prefix>:jobs:active`: leaving those at the literal 'bull:jobs:*' while Bull writes under a different prefix leaves KEDA reading an empty list and queue-depth autoscaling frozen at zero."
  type        = string
  default     = null

  validation {
    condition     = var.redis_key_prefix != null ? trimspace(var.redis_key_prefix) != "" : true
    error_message = "redis_key_prefix must not be blank. Leave it null to keep n8n's own default prefixes."
  }

  # n8n and Bull both use ":" as their own internal key-segment delimiter
  # (e.g. "<prefix>:n8n.commands", "<prefix>:jobs:wait"), so a prefix that
  # itself contains ":", whitespace, or other Redis key-pattern metacharacters
  # would produce a technically-valid but confusing key namespace. Restricted
  # to what both n8n's own default ("n8n") and Bull's ("bull") already look
  # like: alphanumerics, hyphens and underscores.
  validation {
    condition     = var.redis_key_prefix != null ? can(regex("^[A-Za-z0-9_-]+$", var.redis_key_prefix)) : true
    error_message = "redis_key_prefix must contain only letters, digits, hyphens and underscores: it becomes a literal Redis key segment (e.g. \"<prefix>:n8n.commands\", \"<prefix>:jobs:wait\"), and \":\" or whitespace in it would produce a confusing or malformed key namespace."
  }
}

variable "n8n_queue_worker_lock_duration" {
  description = "Milliseconds a worker holds a Bull job lock before it must renew it. Maps to the chart's redis.worker.lockDuration value (QUEUE_WORKER_LOCK_DURATION on the pods); it must go through this chart value rather than n8n_extra_env: once set, the chart computes the variable itself, and chart 2.0 fails the Helm render if an env map names it as well. The QUEUE_ prefix in n8n_managed_env_prefixes rejects every QUEUE_ name from n8n_extra_env at plan time for that reason. Leave null for n8n's own default (60000ms). Lowering it to 10000ms or less additionally requires setting n8n_queue_worker_lock_renew_time explicitly below it: the chart's renewal default is 10000ms, so an unset renewal interval would make the lock expire at or before the first renewal ever fires."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_queue_worker_lock_duration == null ? true : var.n8n_queue_worker_lock_duration >= 1000
    error_message = "n8n_queue_worker_lock_duration must be at least 1000 milliseconds, or null to use n8n's own default. The chart's values.schema.json enforces a minimum of 1000 on redis.worker.lockDuration, so lower values are rejected during Helm schema validation."
  }

  validation {
    condition     = var.n8n_queue_worker_lock_duration == null ? true : var.n8n_queue_worker_lock_duration == floor(var.n8n_queue_worker_lock_duration)
    error_message = "n8n_queue_worker_lock_duration must be a whole number of milliseconds, so this value is rejected at plan time. The chart's values.schema.json declares redis.worker.lockDuration as {\"type\": \"integer\"}, so a fractional value that slipped past this check would only fail later, during Helm schema validation at apply time."
  }
}

variable "n8n_queue_worker_lock_renew_time" {
  description = "Milliseconds between a worker's renewals of its Bull job lock. Maps to the chart's redis.worker.lockRenewTime value (QUEUE_WORKER_LOCK_RENEW_TIME on the pods); like n8n_queue_worker_lock_duration it must go through the chart value rather than n8n_extra_env, for the same reason: the chart computes the variable itself and fails the render on a duplicate. Leave null for n8n's own default (10000ms). This must stay comfortably below n8n_queue_worker_lock_duration: the worker renews on a timer, so a renew interval at or above the lock duration guarantees the lock expires before the next renewal ever fires, and every job then looks stalled to Bull's stalled-job check no matter how healthy the worker is. Lowering it increases Redis command volume proportionally to in-flight jobs."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_queue_worker_lock_renew_time == null ? true : var.n8n_queue_worker_lock_renew_time >= 1000
    error_message = "n8n_queue_worker_lock_renew_time must be at least 1000 milliseconds, or null to use n8n's own default. The chart's values.schema.json enforces a minimum of 1000 on redis.worker.lockRenewTime, so lower values are rejected during Helm schema validation."
  }

  # Compared against effective values rather than literal ones, so this single
  # check also covers a lock duration lowered to 10000ms or below while this
  # variable is left null, where the chart would keep its own 10000ms renewal
  # default. Terraform forbids two variables' validations from referencing each
  # other (it reports a cycle), so the whole invariant is hosted here instead of
  # being split across both variables.
  validation {
    condition     = coalesce(var.n8n_queue_worker_lock_renew_time, 10000) < coalesce(var.n8n_queue_worker_lock_duration, 60000)
    error_message = "The effective Bull lock renewal interval must stay strictly below the effective lock duration, otherwise the lock expires at or before the first renewal ever fires and Bull treats every job as stalled however healthy the worker is. Unset values fall back to the chart's own defaults, 10000ms for n8n_queue_worker_lock_renew_time and 60000ms for n8n_queue_worker_lock_duration, so lowering n8n_queue_worker_lock_duration to 10000ms or less requires setting n8n_queue_worker_lock_renew_time explicitly below it."
  }

  validation {
    condition     = var.n8n_queue_worker_lock_renew_time == null ? true : var.n8n_queue_worker_lock_renew_time == floor(var.n8n_queue_worker_lock_renew_time)
    error_message = "n8n_queue_worker_lock_renew_time must be a whole number of milliseconds, so this value is rejected at plan time. The chart's values.schema.json declares redis.worker.lockRenewTime as {\"type\": \"integer\"}, so a fractional value that slipped past this check would only fail later, during Helm schema validation at apply time."
  }
}

variable "n8n_queue_worker_stalled_interval" {
  description = <<-EOT
    Milliseconds between Bull's checks for stalled jobs. Maps to the chart's
    redis.worker.stalledInterval value (QUEUE_WORKER_STALLED_INTERVAL on the
    pods), not to n8n_extra_env, for the same reason as the two lock
    variables: the chart computes the name itself. Leave null for n8n's own
    default (30000ms).

    n8n itself documents 0 as "disable stall checking", but THAT IS NOT
    REACHABLE THROUGH THIS CHART and this variable cannot offer it. The
    chart's values.schema.json declares redis.worker.stalledInterval as
    {"type": "integer", "minimum": 1000}, so 0 is rejected during schema
    validation ("minimum: got 0, want 1,000") and a quoted "0" is rejected as
    the wrong type ("got string, want integer"). The minimum of 1000 is
    enforced by the validation below so the failure lands at plan time with
    this explanation, rather than as a Helm schema error at apply time that
    names a values path and not a reason.

    Disabling stall checking on this chart therefore requires a chart
    change, and it is worth raising upstream, because of what stall
    detection actually does in n8n v2, which is less than the name suggests.
    n8n hardcodes Bull's maxStalledCount to 0
    (packages/cli/src/scaling/scaling.service.ts), so a job detected as
    stalled is failed PERMANENTLY rather than retried, and n8n's own queue
    recovery only marks such executions "crashed" without re-running them.
    Stall detection therefore never recovers work: it converts a stalled job
    into a failure sooner. Disabling it means a slow-but-alive worker
    finishes its job instead of having it killed, at the cost of a
    genuinely dead worker's job sitting in the active list until queue
    recovery notices.

    Note the related QUEUE_WORKER_MAX_STALLED_COUNT is deliberately NOT
    exposed here. The chart still sets it (redis.worker.maxStalledCount,
    default 1) but n8n v2 removed the environment variable and ships a
    breaking-change rule stating it is ignored, so exposing it would offer
    control that does not exist.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.n8n_queue_worker_stalled_interval == null ? true : var.n8n_queue_worker_stalled_interval >= 1000
    error_message = "n8n_queue_worker_stalled_interval must be at least 1000 milliseconds, or null to use n8n's own default. The chart's values.schema.json enforces a minimum of 1000 on redis.worker.stalledInterval, so lower values (including 0 to disable stall checking) are rejected during Helm schema validation and cannot be set through this module."
  }

  validation {
    condition     = var.n8n_queue_worker_stalled_interval == null ? true : var.n8n_queue_worker_stalled_interval == floor(var.n8n_queue_worker_stalled_interval)
    error_message = "n8n_queue_worker_stalled_interval must be a whole number of milliseconds, so this value is rejected at plan time. The chart's values.schema.json declares redis.worker.stalledInterval as {\"type\": \"integer\"}, so a fractional value that slipped past this check would only fail later, during Helm schema validation at apply time."
  }
}

# ── Main pod availability ─────────────────────────────────────────────────────
# The main pod is a deliberate single point of failure: leader election among
# mains is the licensed piece, so this module runs exactly one and keeps its HPA
# off (see local.k8s_values_hpa). What is left to decide is how that one pod is
# allowed to go away, which is what the inputs here govern.

variable "n8n_main_strategy" {
  description = "How the main Deployment replaces its pod on a rollout. \"Recreate\" (the default) terminates the running main before starting the new one. \"RollingUpdate\" is rendered with maxSurge = 0 and maxUnavailable = 1, which stops a second main being *scheduled* alongside the first but does not make the rollout overlap-free: maxSurge caps the replica count, and a pod that is Terminating still counts as gone for that purpose while its process is very much alive. The Deployment controller scales the old ReplicaSet to zero and then creates the new pod without waiting for the old one to finish, so the outgoing main keeps serving beside the incoming one until it finishes terminating. That window is bounded by the pod's terminationGracePeriodSeconds alone: the kubelet starts that clock when the pod is marked for deletion and runs the preStop hook inside it, so the hook does not extend the budget. (The one exception is small: if the hook is still running when the budget expires, the kubelet grants a single two-second extension before SIGKILL.) This module sizes that period as n8n_termination_grace_period + n8n_prestop_sleep, so the overlap is as long as those two inputs make it: 70 seconds at the defaults, and however long you asked for if you raised either. Only Recreate waits for the old pod to be fully gone. RollingUpdate is offered for callers whose tooling requires that strategy type, and a check block says at plan time what it costs. The chart leaves strategy unset, which gets Kubernetes' own default of RollingUpdate at maxSurge 25%, and 25% of one replica rounds up to one: the new main becomes Ready while the old one is still serving, so every rollout runs two mains for as long as the old pod takes to drain and shut down. n8n elects a leader among mains only under multi-main, a licensed feature this module does not carry, so during that window both pods believe they own the schedule triggers and the pub/sub registrations. Cron workflows fire twice and nothing logs that two mains existed. On a version bump the new main also runs its startup migrations while the old one is still querying the old schema. Overlapping mains are reachable through n8n_extra_helm_values if you have a reason; there is not usually one. Both behaviors described here have been watched on a real cluster: a polled Recreate rollout showed the old pod fully gone before the new one was created, and a RollingUpdate rollout at maxSurge = 0 showed the outgoing and incoming mains coexisting for ~9.5 seconds."
  type        = string
  default     = "Recreate"
  nullable    = false

  validation {
    condition     = contains(["Recreate", "RollingUpdate"], var.n8n_main_strategy)
    error_message = "n8n_main_strategy must be one of: Recreate, RollingUpdate. Recreate waits for the old main to terminate before starting the new one. RollingUpdate renders maxSurge = 0, which is as close as that controller gets, but still starts the new pod while the old one is draining. Kubernetes' own surging default is not offered at all, because it starts the new main before the old one is even asked to stop."
  }
}

variable "n8n_main_pdb_enabled" {
  description = "Whether the chart is asked to render its PodDisruptionBudget over the single main pod. False by default, which is a change from the chart's own default of true. Before chart 1.16.0, the PDB's minAvailable = 1 against this module's replicaCount = 1 set allowed disruptions to zero permanently: `kubectl drain` on whichever node held the main pod never completed, and a Talos node upgrade stalled in drain until it gave up and proceeded by force. Chart 1.16.0 closed that structurally (n8n-io/n8n-hosting#228), and chart 2.0 keeps the fix: templates/pdb.yaml renders only when main runs more than one replica, which this module never does (no multiMain, no hpa.main), so turning this input on no longer creates a PodDisruptionBudget at all under the pinned chart - tests/scripts/check-n8n-chart.sh renders the real chart to prove it. The input is left in place for the day this module might support multiple mains, and to keep a caller's existing tfvars value meaningful rather than silently erroring. Set true only if you are deliberately opting into whatever a future multi-main main pool would need from it; on the single-main topology this module always runs today it is inert either way."
  type        = bool
  default     = false
  nullable    = false
}

# ── HPA: webhook processor pods ───────────────────────────────────────────────

variable "n8n_webhook_hpa_enabled" {
  description = "Whether anything autoscales the webhook processor Deployment on CPU. True by default. Which object provides it depends on k8s_keda_installed, and the input governs both: with KEDA attested the module creates kubernetes_horizontal_pod_autoscaler_v2.n8n_webhook_processor and switches the chart's own webhook HPA off (chart 2.0 skips that HPA only where KEDA scales the webhook processors, which this module never asks for, so left on it would sit beside the module's); without KEDA the chart's HPA is the one, rendered from this same value. Queue depth is deliberately not used here even on the KEDA path: webhook processors are an HTTP ingest tier and the Bull queue they write into is drained by workers, so a deep queue means add workers, never add receivers. Set to false to bring your own autoscaling policy (a VPA, a custom-metrics HPA, or one managed outside Terraform) for the n8n-webhook-processor Deployment instead, which now removes the module's HPA as well as the chart's rather than leaving one behind to fight yours. With this false and nothing else targeting that Deployment it stays fixed at n8n_webhook_hpa_min_replicas: the chart renders webhookProcessor.replicaCount from that same variable unconditionally, so disabling autoscaling does not leave the deployment without a replica count, only without anything that changes it."
  type        = bool
  default     = true
  nullable    = false
}

variable "n8n_webhook_hpa_min_replicas" {
  description = "Minimum replicas for n8n webhook processor pods. HPA will not scale below this. Also becomes the deployment's own replica count: the Helm chart renders spec.replicas unconditionally, so leaving it below the autoscaler floor would make every helm upgrade scale down and then wait for the autoscaler to climb back. Webhook processors take production webhook traffic, so a warm floor is what keeps a traffic ramp from queueing behind pod startup."
  type        = number
  default     = 2
  nullable    = false

  validation {
    condition     = var.n8n_webhook_hpa_min_replicas <= var.n8n_webhook_hpa_max_replicas
    error_message = "n8n_webhook_hpa_min_replicas must not exceed n8n_webhook_hpa_max_replicas; Kubernetes rejects an HPA whose minReplicas is above its maxReplicas."
  }

  validation {
    condition     = var.n8n_webhook_hpa_min_replicas == floor(var.n8n_webhook_hpa_min_replicas) && var.n8n_webhook_hpa_min_replicas >= 1
    error_message = "n8n_webhook_hpa_min_replicas must be a whole number of replicas, 1 or greater. Kubernetes rejects an HPA whose minReplicas is below 1 (scale-to-zero needs the HPAScaleToZero feature gate, which is alpha and off by default)."
  }
}

variable "n8n_webhook_hpa_max_replicas" {
  description = "Maximum replicas for n8n webhook processor pods. HPA will not scale above this. The default of 8 is sized alongside the main and worker ceilings to fit a small cluster. Webhook processors are the cheapest pod family to scale (no task runner sidecar, 300m by default), so this is usually the first ceiling to raise as the cluster grows. The capacity check (k8s_capacity_check_enabled) warns when the ceilings outgrow the cluster; see README.md → \"Sizing\"."
  type        = number
  default     = 8
  nullable    = false

  validation {
    condition     = var.n8n_webhook_hpa_max_replicas == floor(var.n8n_webhook_hpa_max_replicas) && var.n8n_webhook_hpa_max_replicas >= 1
    error_message = "n8n_webhook_hpa_max_replicas must be a whole number of replicas, 1 or greater. Kubernetes rejects an HPA whose maxReplicas is below 1, and a fractional value is not a replica count."
  }
}

variable "n8n_webhook_hpa_cpu_threshold" {
  description = "Target average CPU utilization (%) that triggers scaling of n8n webhook pods."
  type        = number
  default     = 65

  validation {
    condition     = var.n8n_webhook_hpa_cpu_threshold == floor(var.n8n_webhook_hpa_cpu_threshold) && var.n8n_webhook_hpa_cpu_threshold >= 1 && var.n8n_webhook_hpa_cpu_threshold <= 100
    error_message = "n8n_webhook_hpa_cpu_threshold is a target average CPU utilization percentage, so it must be a whole number between 1 and 100. Values above 100 are accepted by Kubernetes but mean the HPA only scales once pods exceed their own CPU request, which is not what this input is for."
  }
}

variable "n8n_webhook_hpa_scale_up_stabilization_window_seconds" {
  description = "Seconds the webhook processor HPA looks back before scaling up, via the HPA's behavior.scaleUp.stabilizationWindowSeconds. Kubernetes' own default is 0 (scale up immediately), which this module preserves by default. A short CPU spike right after a pod boots (e.g. from N8N_REINSTALL_MISSING_PACKAGES=true reinstalling community packages, see n8n_reinstall_missing_packages) can read as sustained high utilization and trigger a scale-up that a slightly longer window would absorb. Raise this (e.g. to 300) to require CPU to stay above threshold for that long before adding pods. Must be between 0 and 3600, the range the Kubernetes API enforces. It applies to the HPA this module creates, which is the webhook processors' autoscaler when KEDA is attested (k8s_keda_installed = true). Without KEDA the chart's own HPA is the autoscaler, and its template has no behavior block (chart 2.0's schema rejects the key), so this input has no effect there."
  type        = number
  default     = 0

  validation {
    condition     = var.n8n_webhook_hpa_scale_up_stabilization_window_seconds == floor(var.n8n_webhook_hpa_scale_up_stabilization_window_seconds) && var.n8n_webhook_hpa_scale_up_stabilization_window_seconds >= 0 && var.n8n_webhook_hpa_scale_up_stabilization_window_seconds <= 3600
    error_message = "n8n_webhook_hpa_scale_up_stabilization_window_seconds must be a whole number between 0 and 3600 seconds, the range the Kubernetes HPA API enforces; the API also types it as an integer."
  }
}

# ── Observability ─────────────────────────────────────────────────────────────

variable "n8n_metrics_enabled" {
  description = "Enable n8n's built-in Prometheus metrics endpoint. When true, the module sets three env vars in the n8n Helm release's env.shared map, which the chart loads into every n8n container (main, worker, webhook processor): N8N_METRICS=true, N8N_METRICS_INCLUDE_QUEUE_METRICS=true and N8N_METRICS_INCLUDE_CACHE_METRICS=true. The latter two are on because queue and cache depth are the numbers that make a queue-mode deployment legible. All three are reserved names, so set them through this input rather than n8n_extra_env. Note that the endpoint being on is not the same as the metrics being on: n8n gates its metric families behind separate N8N_METRICS_INCLUDE_* toggles and most default to false, so with only these three set the endpoint answers while reporting nothing about webhooks, the scheduler, the DB pool, SSRF blocks or DNS cache. Those remaining groups stay the caller's to set through n8n_extra_env; on n8n 2.34.6 turning all of them on took one instance from 66 to 127 distinct metric names, for roughly 1,700 extra series. n8n exposes /metrics on its existing HTTP port (5678), the same port and service the chart already publishes for the UI/API. The n8n Helm chart at the currently pinned version (see n8n_chart_version) exposes no top-level metrics / serviceMonitor block of its own, so this toggle is intentionally env-var-only. Scrape configuration (Prometheus scrape annotations or a ServiceMonitor CR) is left to the caller's monitoring stack; in practice the main pod's Service is the meaningful scrape target. Defaults to false; when false the env var is omitted entirely so n8n's own defaults apply."
  type        = bool
  default     = false
}

variable "n8n_templates_enabled" {
  description = "Enable n8n's workflow templates and template suggestions. Maps to N8N_TEMPLATES_ENABLED. When false, sets N8N_TEMPLATES_ENABLED=false on all n8n pods (main, worker, webhook processor) via env.shared. Defaults to true, matching n8n's own default. The value is rendered explicitly either way, so the deployed env states the choice rather than leaning on n8n's default. Set to false to hide the templates library, e.g. when enforcing curated internal workflows."
  type        = bool
  default     = true
}

variable "n8n_personalization_enabled" {
  description = "Whether n8n asks users personalization survey questions and tailors content/recommendations based on the answers. Maps to N8N_PERSONALIZATION_ENABLED. When false, sets N8N_PERSONALIZATION_ENABLED=false on all n8n pods (main, worker, webhook processor) via env.shared. Defaults to true, matching n8n's own default. The value is rendered explicitly either way, so the deployed env states the choice rather than leaning on n8n's default. Set to false to skip the personalization survey, e.g. on shared or ephemeral instances."
  type        = bool
  default     = true
}

# ── Community packages ────────────────────────────────────────────────────────

variable "n8n_reinstall_missing_packages" {
  description = "Reinstall community packages that are recorded in the database but missing from a pod's local filesystem at startup. Maps to N8N_REINSTALL_MISSING_PACKAGES. n8n stores installed community packages on the pod's filesystem, which is ephemeral, so a rescheduled or newly scaled-up worker comes up without them and nodes installed through the UI fail to load on that pod. Enabling this makes every pod (main, worker and webhook processor) reinstall the recorded packages on boot, which is what lets community nodes work reliably in queue mode. n8n defaults this to false; when false the env var is omitted entirely so n8n's own default applies. When true, size the webhook processor above this module's defaults: every pod runs npm installs at boot and n8n rebroadcasts installs to all pods over pubsub, so a rolling restart makes every webhook pod install repeatedly at once. Against low CPU and memory this causes HPA thrash and OOMKilled crash loops; see n8n_webhook_cpu_request, n8n_webhook_memory_limit and docs/troubleshooting.md."
  type        = bool
  default     = false
  # check.webhook_resources_sized_for_reinstall_missing_packages branches its
  # condition on this input; a null condition aborts the plan from a warn-only
  # block, so an explicit null must fall back to the default instead.
  nullable = false
}

variable "n8n_community_packages_registry" {
  description = "npm registry community packages are installed from (e.g. <https://npm.internal.example.com>). Maps to N8N_COMMUNITY_PACKAGES_REGISTRY, which n8n gates behind a specific licensed feature rather than a license key alone: any value other than <https://registry.npmjs.org> makes installs throw FeatureNotLicensedError unless the instance is entitled to COMMUNITY_NODES_CUSTOM_REGISTRY (`getNpmRegistry` in community-packages.service.ts). Confirm that entitlement before setting this, since an unentitled instance breaks community-package installs instead of falling back to the public registry. Point this at a private mirror to install community nodes from an internal registry instead of the public npm one, e.g. when egress to registry.npmjs.org is blocked or packages are vendored. n8n defaults to <https://registry.npmjs.org>; when this is null (the default) the env var is omitted entirely so n8n's own default applies. A mirror that requires authentication also needs N8N_COMMUNITY_PACKAGES_AUTH_TOKEN, which this module does not manage; pass it via n8n_extra_env, keeping in mind that n8n_extra_env values are stored in plaintext in the Helm release and Terraform state. Baking packages into a custom image via n8n_image_repository avoids registry access at pod start entirely."
  type        = string
  default     = null

  validation {
    # A scheme check alone accepted a bare "https://", which n8n only rejects
    # when it first tries to install a package. Require a host, and a numeric
    # port if one is given, so a truncated value fails at plan instead.
    condition     = var.n8n_community_packages_registry == null ? true : can(regex("^https?://[A-Za-z0-9._~-]+(:[0-9]+)?(/[^[:space:]]*)?$", var.n8n_community_packages_registry))
    error_message = "n8n_community_packages_registry must be a registry URL with a host, starting with http:// or https://, with an optional numeric port and path, and no whitespace (e.g. https://npm.internal.example.com, https://npm.internal.example.com:4873/repository/npm-group). Set to null to use n8n's default (https://registry.npmjs.org)."
  }
}

variable "n8n_custom_extensions_path" {
  description = "Absolute path inside the n8n container that n8n scans for custom nodes at startup (e.g. \"/opt/n8n-nodes\"). Maps to N8N_CUSTOM_EXTENSIONS, and is set on every pod type (main, worker, webhook processor). This is the supported way to ship nodes baked into a custom image: since n8n 1.0 the loader no longer picks up nodes from the image's global node_modules, so a plain npm install into the image is never seen (n8n v10 migration guide, and packages/cli/src/load-nodes-and-credentials.ts). Something has to put files at this path, so either set n8n_image_repository to an image that baked them in, or mount a volume that carries them with n8n_extra_volumes and n8n_extra_volume_mounts; a path with neither behind it warns at plan time. The path must be outside /home/node/.n8n, which the chart mounts over on main pods (see the validation below). Two caveats that no Terraform input can fix. First, nodes loaded this way are registered under the package name CUSTOM, so a node whose type was n8n-nodes-example.myNode when installed from npm becomes CUSTOM.myNode, and existing workflows referencing the npm-qualified type will not resolve. Second, only one directory is exposed even though n8n accepts a semicolon-separated list, because every custom directory is registered under the same CUSTOM key and each one overwrites the last, so all but the final directory are silently dropped. Leave null (the default) to omit the env var entirely."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_custom_extensions_path == null ? true : can(regex("^/[^[:space:];]*$", var.n8n_custom_extensions_path))
    error_message = "n8n_custom_extensions_path must be an absolute container path with no whitespace and no semicolon (e.g. \"/opt/n8n-nodes\"). n8n splits N8N_CUSTOM_EXTENSIONS on \";\", so a semicolon here would be parsed as two directories and silently drop all but the last."
  }

  validation {
    # The shadowing check below is a string comparison, so it only holds if the
    # mounted directory has a single spelling. /home/node//.n8n/custom,
    # /home/node/./.n8n/custom and /opt/../home/node/.n8n/custom all resolve
    # inside the mount in the container while slipping past a startswith() on
    # the raw value. Requiring a canonical path is the sound fix: abspath()
    # would normalize against the machine running Terraform rather than the
    # container filesystem, and rewrites separators on Windows.
    condition     = var.n8n_custom_extensions_path == null ? true : !can(regex("//|/\\.\\.?(/|$)", var.n8n_custom_extensions_path))
    error_message = "n8n_custom_extensions_path must be a canonical path: no repeated slashes and no \".\" or \"..\" components (e.g. \"/opt/n8n-nodes\"). Those spellings resolve to the same directory inside the container but would slip past the /home/node/.n8n shadowing check."
  }

  validation {
    condition     = var.n8n_custom_extensions_path == null ? true : (var.n8n_custom_extensions_path == "/" || !endswith(var.n8n_custom_extensions_path, "/"))
    error_message = "n8n_custom_extensions_path must not end in a trailing slash (e.g. \"/opt/n8n-nodes\", not \"/opt/n8n-nodes/\"). Same reason as the canonical-path rule above: the two spellings are the same directory to the container but different strings to the coverage check in n8n.tf, which compares this path against n8n_extra_volume_mounts entries literally."
  }

  validation {
    # The chart mounts the `data` volume at /home/node/.n8n on the main
    # deployment only (templates/deployment-main.yaml), and the module leaves
    # persistence.enabled at the chart default, so that volume is an emptyDir.
    # Anything the image placed under that path is therefore hidden on mains
    # while still present on workers and webhook processors: the nodes load on
    # some pod types and not others, which surfaces as workflows that run on a
    # worker but fail to open in the editor.
    condition = var.n8n_custom_extensions_path == null ? true : !(
      var.n8n_custom_extensions_path == "/home/node/.n8n" ||
      startswith(var.n8n_custom_extensions_path, "/home/node/.n8n/")
    )
    error_message = "n8n_custom_extensions_path must not be inside /home/node/.n8n. The chart mounts an emptyDir there on main pods, which hides whatever the image baked in, so the nodes would load on workers and webhook processors but not on mains. Use a path outside it, for example /opt/n8n-nodes."
  }
}

variable "n8n_binary_data_mode" {
  description = "Where n8n writes the binary payloads a workflow produces: \"database\" stores them as base64 inside the execution row, \"filesystem\" writes them to disk under n8n_binary_data_path. Defaults to \"database\", which is what n8n itself does in queue mode and therefore what this module has always produced; changing it is opt-in. The default is safe rather than good. Every binary a workflow touches is base64 in a Postgres row, so a 10MB attachment is roughly 13MB of WAL, replication traffic and backup, and execution pruning becomes the only thing reclaiming it. \"filesystem\" avoids that, and in queue mode it needs a volume all three pod types share: main, worker and webhook-processor each handle different stages of the same execution, and a payload written to one pod's local disk does not exist for the next. The module refuses filesystem without a mount covering the path, because that combination reports success and loses data."
  type        = string
  default     = "database"
  nullable    = false

  validation {
    condition     = contains(["database", "filesystem"], var.n8n_binary_data_mode)
    error_message = "n8n_binary_data_mode must be one of: database, filesystem. n8n also supports \"s3\", which this module does not configure: it pins s3.enabled false with no input to turn it on, so selecting it here would name a backend that was never set up."
  }

  validation {
    # The failure this prevents is silent. Filesystem mode with no shared
    # volume gives every pod its own empty directory, so a worker writes a
    # payload the main pod cannot read and the execution reports success with
    # a broken reference. Nothing errors, nothing logs, and the loss surfaces
    # whenever someone opens an old execution.
    condition = var.n8n_binary_data_mode != "filesystem" || anytrue([
      for mount in var.n8n_extra_volume_mounts :
      mount.read_only == false && (
        var.n8n_binary_data_path == mount.mount_path ||
        startswith(var.n8n_binary_data_path, "${mount.mount_path}/")
      )
    ])
    error_message = "n8n_binary_data_mode = \"filesystem\" needs a writable mount in n8n_extra_volume_mounts covering n8n_binary_data_path, backed by an RWX volume in n8n_extra_volumes. This module always runs queue mode, where main, worker and webhook-processor handle different stages of one execution, so a payload on one pod's local disk is invisible to the next. Without the shared mount the execution still reports success and the data is gone. Add the volume and the mount, or leave the mode at \"database\"."
  }
}

variable "n8n_binary_data_path" {
  description = "Directory n8n writes binary payloads to when n8n_binary_data_mode is \"filesystem\", rendered as N8N_STORAGE_PATH with n8n appending its own storage/ subdirectory. Ignored in database mode. Keep it outside /home/node/.n8n: the chart already mounts its own data volume there on the main pod, and nesting one mount inside another is a way to lose track of which pod sees what. Note the task-runner sidecar does not receive n8n_extra_volume_mounts, so this path exists in the n8n container only."
  type        = string
  default     = "/opt/n8n-shared"
  nullable    = false

  validation {
    # Written with strcontains and split rather than one regex: an HCL string
    # is not a raw literal, so the backslashes a path regex needs are an
    # escape-sequence trap for the next person to touch this.
    condition = alltrue([
      startswith(var.n8n_binary_data_path, "/"),
      !endswith(var.n8n_binary_data_path, "/"),
      !can(regex("[[:space:]]", var.n8n_binary_data_path)),
      !strcontains(var.n8n_binary_data_path, "//"),
      !contains(split("/", var.n8n_binary_data_path), "."),
      !contains(split("/", var.n8n_binary_data_path), ".."),
    ])
    error_message = "n8n_binary_data_path must be an absolute path with no trailing slash, no whitespace, no empty segments and no . or .. components."
  }
}

variable "n8n_extra_volumes" {
  description = "Volumes to add to the main, worker and webhook-processor pods, mapped to the chart's extraVolumes. Each entry needs a name and exactly one source: config_map, secret, or persistent_volume_claim. Those three are the sources that can carry files into a pod on their own, which is the point of the input: paired with n8n_extra_volume_mounts and n8n_custom_extensions_path, they load community nodes from a ConfigMap or a shared ReadWriteMany claim instead of from a custom image, which is the alternative to rebuilding an image for every package change. Other uses fit too, a CA bundle from a secret being the common one. default_mode is an octal string (\"0644\"), not a number, because Terraform reads a leading zero as decimal and would silently apply the wrong permissions. Volume sources beyond those three (csi, nfs, projected) are not exposed. Names must be unique, and \"data\" and \"task-runner-config\" are reserved by the chart."
  type = list(object({
    name = string
    config_map = optional(object({
      name         = string
      default_mode = optional(string)
    }))
    secret = optional(object({
      secret_name  = string
      default_mode = optional(string)
    }))
    persistent_volume_claim = optional(object({
      claim_name = string
      read_only  = optional(bool)
    }))
  }))
  default = []

  validation {
    condition = alltrue([
      for volume in var.n8n_extra_volumes :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", volume.name)) && length(volume.name) <= 63
    ])
    error_message = "Every n8n_extra_volumes name must be a DNS-1123 label, which is what Kubernetes requires of a volume name: 63 characters or fewer of lowercase alphanumerics and hyphens, starting and ending with an alphanumeric (e.g. \"custom-nodes\")."
  }

  validation {
    condition     = length(distinct([for volume in var.n8n_extra_volumes : volume.name])) == length(var.n8n_extra_volumes)
    error_message = "n8n_extra_volumes names must be unique. Kubernetes rejects a pod spec with two volumes of the same name, so the whole release fails to render rather than one entry losing out."
  }

  validation {
    # `data` is the chart's own volume, mounted at /home/node/.n8n on main pods.
    # `task-runner-config` appears when taskRunners.customConfig is enabled.
    # Reusing either name collides inside the rendered pod spec.
    condition = alltrue([
      for volume in var.n8n_extra_volumes :
      !contains(["data", "task-runner-config"], volume.name)
    ])
    error_message = "n8n_extra_volumes must not use the names \"data\" or \"task-runner-config\". The chart declares both itself (data is the n8n home volume on main pods), and a duplicate volume name makes Kubernetes reject the whole pod spec. Pick another name."
  }

  validation {
    condition = alltrue([
      for volume in var.n8n_extra_volumes :
      length([
        for source in [volume.config_map, volume.secret, volume.persistent_volume_claim] :
        source if source != null
      ]) == 1
    ])
    error_message = "Every n8n_extra_volumes entry must set exactly one of config_map, secret or persistent_volume_claim. A volume with no source, or with two, is not a thing Kubernetes can mount."
  }

  validation {
    # The `if` filters run before the mode is read, so an entry whose source is
    # a persistent_volume_claim never has default_mode looked up on a null.
    condition = alltrue([
      for mode in concat(
        [for volume in var.n8n_extra_volumes : volume.config_map.default_mode if volume.config_map != null],
        [for volume in var.n8n_extra_volumes : volume.secret.default_mode if volume.secret != null],
      ) : mode == null ? true : can(regex("^0?[0-7]{3}$", mode))
    ])
    error_message = "Every default_mode in n8n_extra_volumes must be a three-digit octal string, optionally with a leading zero (e.g. \"0644\" or \"755\"). It is a string on purpose: Terraform reads the number 0644 as decimal 644, which is octal 1204, so the files would land with permissions nobody asked for."
  }
}

variable "n8n_extra_volume_mounts" {
  description = "Where the n8n container mounts the volumes declared in n8n_extra_volumes, mapped to the chart's extraVolumeMounts. Applies to the main, worker and webhook-processor pods alike, and to the n8n container only, not the task runner sidecar. Every name here must match a name in n8n_extra_volumes, which is checked at plan time rather than left to fail at pod start. read_only defaults to true, so a mount that has to be written needs to say so. Use this with n8n_custom_extensions_path to load community nodes from a volume rather than from a custom image; when a mount covers that path, the module stops warning that the path has nothing behind it."
  type = list(object({
    name       = string
    mount_path = string
    sub_path   = optional(string)
    read_only  = optional(bool, true)
  }))
  default = []

  validation {
    condition = alltrue([
      for mount in var.n8n_extra_volume_mounts :
      contains([for volume in var.n8n_extra_volumes : volume.name], mount.name)
    ])
    error_message = "Every n8n_extra_volume_mounts name must match a volume declared in n8n_extra_volumes. A mount referring to a volume that does not exist leaves the pods stuck in CreateContainerConfigError, which is a slow way to learn about a typo."
  }

  validation {
    condition = alltrue([
      for mount in var.n8n_extra_volume_mounts :
      can(regex("^/[^[:space:]]*$", mount.mount_path)) && !can(regex("//|/\\.\\.?(/|$)", mount.mount_path))
    ])
    error_message = "Every n8n_extra_volume_mounts mount_path must be a canonical absolute path with no whitespace: no repeated slashes and no \".\" or \"..\" components (e.g. \"/opt/n8n-nodes\"). The canonical form is what makes the collision checks below comparisons rather than guesses."
  }

  validation {
    # Every other rule here is a string comparison, so one directory has to have
    # one spelling. "/home/node/.n8n/" is the same mount target as
    # "/home/node/.n8n" and would slip past the check below it, and a trailing
    # slash also breaks the prefix test that decides whether a mount covers
    # n8n_custom_extensions_path, turning a working config into a warning.
    condition = alltrue([
      for mount in var.n8n_extra_volume_mounts :
      !endswith(mount.mount_path, "/")
    ])
    error_message = "No n8n_extra_volume_mounts mount_path may end in a slash: write \"/opt/n8n-nodes\", not \"/opt/n8n-nodes/\". The two name the same directory, so allowing both would let a mount collide with one the chart already declares while comparing as different, and would break the test for whether a mount covers n8n_custom_extensions_path. Mounting at \"/\" is rejected by the same rule, which is intended."
  }

  validation {
    condition = alltrue([
      for mount in var.n8n_extra_volume_mounts :
      mount.mount_path != "/home/node/.n8n"
    ])
    error_message = "n8n_extra_volume_mounts must not mount at /home/node/.n8n exactly. The chart already mounts its own `data` volume there on main pods, and Kubernetes rejects a container with two mounts on the same path, so the release would fail to apply. A path underneath it is fine, as is any path outside it."
  }

  validation {
    condition     = length(distinct([for mount in var.n8n_extra_volume_mounts : mount.mount_path])) == length(var.n8n_extra_volume_mounts)
    error_message = "n8n_extra_volume_mounts mount_path values must be unique. Two mounts on one path is a pod spec Kubernetes rejects outright."
  }
}

# n8n_extra_ca_pem lives under the "Community packages" banner above, next to
# n8n_extra_volumes/n8n_extra_volume_mounts it reserves against: no new banner
# line here, see scripts/check-variable-banners.sh and AGENTS.md's banner
# table. Ported from the AWS sibling (n8n-io/terraform-aws-n8n#202, itself
# tracking n8n-io/terraform-aws-n8n#203). Reserves a fixed volume name, mount
# path and env var name, but only while this input is set: see n8n.tf and
# locals.tf for the Secret and the translation, and docs/tls-proxy.md for the
# operational picture.

variable "n8n_extra_ca_pem" {
  description = "PEM-encoded CA certificate(s) the n8n containers trust for outbound TLS in addition to Node's built-in roots. Use it when egress passes through a TLS-inspecting proxy, or n8n calls endpoints signed by a private CA. The module stores the PEM in a module-managed Secret (public certificates only; a private key block is rejected at plan time), mounts it read-only at /etc/n8n-certs/ca-bundle.crt on main, worker and webhook-processor pods and sets NODE_EXTRA_CA_CERTS to that path. Changing the PEM rolls the pods through a checksum/extra-ca pod annotation, because Node reads the file once at start. Applies to the n8n containers only: the task runner sidecar is a separate container and does not inherit it, nor does it get the mount. Proxy routing itself (HTTP_PROXY, HTTPS_PROXY, NO_PROXY) stays in n8n_extra_env; see docs/tls-proxy.md. While this input is set, n8n_extra_env and n8n_extra_env_from_secret may not set NODE_EXTRA_CA_CERTS, n8n_extra_volumes may not use the volume name \"ca-bundle\", and n8n_extra_volume_mounts may not use the mount path /etc/n8n-certs/ca-bundle.crt. Null (the default) leaves all three free."
  type        = string
  default     = null

  validation {
    condition     = var.n8n_extra_ca_pem == null ? true : can(regex("-----BEGIN CERTIFICATE-----\\s*[A-Za-z0-9+/=][A-Za-z0-9+/=\\s]*-----END CERTIFICATE-----", var.n8n_extra_ca_pem))
    error_message = "n8n_extra_ca_pem must contain at least one PEM-encoded certificate: a -----BEGIN CERTIFICATE----- line, non-empty base64 content, and a matching -----END CERTIFICATE----- line."
  }

  validation {
    condition     = var.n8n_extra_ca_pem == null ? true : !can(regex("PRIVATE KEY-----", var.n8n_extra_ca_pem))
    error_message = "n8n_extra_ca_pem must contain certificates only; remove any private key block."
  }

  validation {
    condition     = var.n8n_extra_ca_pem == null ? true : !contains([for volume in var.n8n_extra_volumes : volume.name], "ca-bundle")
    error_message = "n8n_extra_ca_pem reserves the volume name \"ca-bundle\" while set. Rename or remove the conflicting n8n_extra_volumes entry."
  }

  validation {
    condition     = var.n8n_extra_ca_pem == null ? true : !contains([for mount in var.n8n_extra_volume_mounts : mount.mount_path], "/etc/n8n-certs/ca-bundle.crt")
    error_message = "n8n_extra_ca_pem reserves the mount path \"/etc/n8n-certs/ca-bundle.crt\" while set. Move or remove the conflicting n8n_extra_volume_mounts entry."
  }

  validation {
    condition = var.n8n_extra_ca_pem == null ? true : !contains(
      concat(
        [for e in var.n8n_extra_env : e.name],
        [for e in var.n8n_extra_env_from_secret : e.name],
      ),
      "NODE_EXTRA_CA_CERTS",
    )
    error_message = "n8n_extra_ca_pem reserves NODE_EXTRA_CA_CERTS, in n8n_extra_env and n8n_extra_env_from_secret alike, while set. It points at the Secret-backed bundle this input mounts; remove the conflicting entry."
  }
}

# ── Sidecars ──────────────────────────────────────────────────────────────────
# The chart's extraContainers/extraInitContainers, typed to the fields a sidecar
# actually uses rather than to the whole Kubernetes container schema. That is
# the same trade n8n_extra_volumes makes by exposing three volume sources out of
# a dozen: a typed subset validates at plan time and reads as documentation,
# where `any` would accept a misspelt key and fail at pod start. Anything the
# subset does not cover is still reachable through n8n_extra_helm_values.

variable "n8n_extra_containers" {
  description = "Sidecar containers to add to the main, worker and webhook-processor pods, mapped to the chart's extraContainers. Each entry needs a name and an image; everything else is optional. A sidecar shares the pod's network namespace, so it reaches n8n on localhost:5678 without any service in between, which is what makes a log shipper, an auth proxy or a metrics exporter work. Mount a volume declared in n8n_extra_volumes with volume_mounts, using the same names. Field coverage is deliberately partial: probes, lifecycle hooks and securityContext are not exposed, and a sidecar needing those belongs in n8n_extra_helm_values. Names must not collide with the containers the chart already runs (n8n, and the task runner when enabled)."
  type = list(object({
    name    = string
    image   = string
    command = optional(list(string))
    args    = optional(list(string))
    env = optional(list(object({
      name  = string
      value = string
    })), [])
    ports = optional(list(object({
      name           = optional(string)
      container_port = number
    })), [])
    volume_mounts = optional(list(object({
      name       = string
      mount_path = string
      sub_path   = optional(string)
      read_only  = optional(bool, true)
    })), [])
    resources = optional(object({
      cpu_request    = optional(string)
      cpu_limit      = optional(string)
      memory_request = optional(string)
      memory_limit   = optional(string)
    }))
  }))
  default = []

  validation {
    condition     = length(distinct([for c in var.n8n_extra_containers : c.name])) == length(var.n8n_extra_containers)
    error_message = "Every n8n_extra_containers name must be unique: Kubernetes rejects a pod with two containers of the same name, and the rejection names the pod rather than this input."
  }

  validation {
    condition = alltrue([
      for c in var.n8n_extra_containers :
      !contains(["n8n", "task-runner"], c.name)
    ])
    error_message = "n8n_extra_containers may not use the names \"n8n\" or \"task-runner\": the chart already runs those, and a duplicate name fails at pod admission rather than at plan time."
  }

  validation {
    condition = alltrue([
      for c in var.n8n_extra_containers :
      alltrue([for m in c.volume_mounts : startswith(m.mount_path, "/") && !endswith(m.mount_path, "/")])
    ])
    error_message = "Every n8n_extra_containers volume_mounts mount_path must be absolute and must not end in a slash (e.g. \"/var/log/n8n\"), matching the rule n8n_extra_volume_mounts follows."
  }
}

variable "n8n_extra_init_containers" {
  description = "Init containers to add to the main, worker and webhook-processor pods, mapped to the chart's extraInitContainers. Same shape as n8n_extra_containers, and the same partial field coverage. These run to completion before n8n starts, so use them to prepare a volume: fetch a CA bundle, warm a cache, or unpack community nodes into a shared claim. A failing init container holds the pod in Init state indefinitely rather than crash-looping, which reads as a stuck rollout, so keep them short and make them idempotent."
  type = list(object({
    name    = string
    image   = string
    command = optional(list(string))
    args    = optional(list(string))
    env = optional(list(object({
      name  = string
      value = string
    })), [])
    volume_mounts = optional(list(object({
      name       = string
      mount_path = string
      sub_path   = optional(string)
      read_only  = optional(bool, false)
    })), [])
    resources = optional(object({
      cpu_request    = optional(string)
      cpu_limit      = optional(string)
      memory_request = optional(string)
      memory_limit   = optional(string)
    }))
  }))
  default = []

  validation {
    condition     = length(distinct([for c in var.n8n_extra_init_containers : c.name])) == length(var.n8n_extra_init_containers)
    error_message = "Every n8n_extra_init_containers name must be unique: Kubernetes rejects a pod with two init containers of the same name."
  }
}


variable "n8n_community_packages_prevent_loading" {
  description = "Prevent installed community packages from being loaded at runtime. Maps to N8N_COMMUNITY_PACKAGES_PREVENT_LOADING. When true, n8n leaves the community-packages management surface in place but skips loading the package code, which is useful for locking an instance down without uninstalling. Leave false (the default) for community nodes to load and execute. n8n defaults this to false; when false the env var is omitted entirely so n8n's own default applies."
  type        = bool
  default     = false
}

# n8n defaults that n8n 3.0 changed
# n8n 2.x warned on every pod start that the defaults behind these four variables
# would be reduced or flipped in a future version, and asked operators to set
# them explicitly to keep the n8n 2.x behavior (see DeprecationService in
# packages/cli/src/deprecation/deprecation.service.ts).
#
# n8n 3.0 made those changes, and all four default to null here: the module
# leaves them at whatever n8n decides and exposes the lever rather than freezing
# n8n 2.x's value on every deployment's behalf. Setting one of them is an
# operator saying "my workflows need this", which is a claim the module cannot
# make for them. The task timeout used to be pinned at 300 here; it follows n8n
# now, like the other three, so callers who need longer Code node tasks set it.

variable "n8n_task_runner_timeout" {
  description = "Seconds a Code node task may run in a task runner before n8n aborts it. Maps to N8N_RUNNERS_TASK_TIMEOUT, set in both env.shared (every n8n container) and env.taskRunner (the runner sidecar), because n8n and the runner each apply the limit. Not to be confused with n8n_task_runner_request_timeout, which is how long n8n waits for a runner to *accept* a task rather than how long the task may then run. Defaults to null, which omits the variable so n8n's own default applies: 60 seconds on n8n 3.x. Earlier module versions pinned 300, n8n 2.x's default for JavaScript tasks; set 300 to keep that, or raise it for genuinely long-running tasks. Has no effect when n8n_task_runners_enabled = false."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_task_runner_timeout == null ? true : (var.n8n_task_runner_timeout == floor(var.n8n_task_runner_timeout) && var.n8n_task_runner_timeout > 0)
    error_message = "n8n_task_runner_timeout must be a whole number of seconds greater than 0, or null to use n8n's default."
  }
}

variable "n8n_unverified_packages_enabled" {
  description = "Allow installing community packages that n8n has not verified. Maps to N8N_UNVERIFIED_PACKAGES_ENABLED. Null (the default) omits the env var so n8n's own default applies, which is false on n8n 3.x: n8n does not install or load community packages it has not verified, and unverified packages already installed stop loading. n8n 2.x's default was true. Set this to true to keep the n8n 2.x behavior, or to false to state the stricter one explicitly. The module does not pin it, because this is n8n tightening a security default, and freezing the permissive value on every deployment's behalf is not a decision this module should make."
  type        = bool
  default     = null
}

variable "n8n_compression_max_decompressed_size_bytes" {
  description = "Largest decompressed payload the Compression node will produce, in bytes. Maps to N8N_COMPRESSION_NODE_MAX_DECOMPRESSED_SIZE_BYTES. Null (the default) omits the env var so n8n's own default applies, which is 256 MiB (268435456) on n8n 3.x, down from 2 GiB (2147483648) on n8n 2.x. This is a zip-bomb limit, so the reduction is a hardening rather than a regression; set this only if workflows genuinely decompress archives larger than n8n's default allows, and set it to the value those workflows need rather than to the old default."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_compression_max_decompressed_size_bytes == null ? true : (var.n8n_compression_max_decompressed_size_bytes == floor(var.n8n_compression_max_decompressed_size_bytes) && var.n8n_compression_max_decompressed_size_bytes > 0)
    error_message = "n8n_compression_max_decompressed_size_bytes must be a whole number of bytes greater than 0 when set. There is no fractional byte."
  }
}

variable "n8n_compression_max_zip_entries" {
  description = "Largest number of entries the Compression node will extract from one archive. Maps to N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES. Null (the default) omits the env var so n8n's own default applies, which is 1000 on n8n 3.x, down from 5000 on n8n 2.x. Like n8n_compression_max_decompressed_size_bytes this is a zip-bomb limit, so the reduction hardens rather than breaks; set it only for workflows that genuinely process archives with more entries than n8n's default allows."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_compression_max_zip_entries == null ? true : (var.n8n_compression_max_zip_entries == floor(var.n8n_compression_max_zip_entries) && var.n8n_compression_max_zip_entries > 0)
    error_message = "n8n_compression_max_zip_entries must be a whole number of entries greater than 0 when set. It counts files in an archive."
  }
}

# OpenTelemetry tracing
# Wired to N8N_OTEL_* env vars in the n8n Helm release's env.shared map, which
# the chart loads into every n8n container (main, worker, webhook
# processor). This matches the n8n OpenTelemetry docs' queue-mode requirement:
# https://docs.n8n.io/hosting/logging-monitoring/opentelemetry/
#
# The collector / Jaeger receiver itself is intentionally out of scope for this
# module. Deploy it via a separate Terraform module (or directly) and point
# n8n_otel_exporter_otlp_endpoint at it.
#
# When n8n_otel_enabled = false (the default), no N8N_OTEL_* env vars are
# emitted at all and the OpenTelemetry SDK is not loaded. The individual tuning
# variables (endpoint, headers, service name, sample rate, span inclusion,
# outbound injection, production-only filtering) default to null; when an
# individual value is null the corresponding env var is omitted entirely so
# n8n's own default applies. Only set the values you actually need to override.

variable "n8n_otel_enabled" {
  description = "Master switch for n8n's OpenTelemetry workflow + node tracing. When true, the module sets N8N_OTEL_ENABLED=true on all n8n containers (main, worker, webhook processor) via the Helm release's env.shared map. When false (the default), no OpenTelemetry env vars are emitted and the SDK is not loaded. The OpenTelemetry collector / Jaeger receiver is out of scope for this module. Deploy it separately and point n8n_otel_exporter_otlp_endpoint at it. See <https://docs.n8n.io/hosting/logging-monitoring/opentelemetry/> for the underlying n8n contract."
  type        = bool
  default     = false
}

variable "n8n_otel_exporter_otlp_endpoint" {
  description = "Base URL of the OTLP HTTP endpoint to export traces to (e.g. <http://otel-collector.observability.svc.cluster.local:4318> for an in-cluster collector). When set, maps to N8N_OTEL_EXPORTER_OTLP_ENDPOINT. n8n appends /v1/traces to this value internally, so point at the base URL, not the traces path. Leave null to use n8n's default (<http://localhost:4318>), which only works if a sidecar collector is colocated in each n8n pod (this module does not deploy one). Ignored when n8n_otel_enabled = false."
  type        = string
  default     = null

  # Null-safe ternary, per AGENTS.md's consistency rule for guard-style
  # conditions: only validate the scheme when a value is set.
  validation {
    condition = var.n8n_otel_exporter_otlp_endpoint == null ? true : (
      startswith(var.n8n_otel_exporter_otlp_endpoint, "http://") ||
      startswith(var.n8n_otel_exporter_otlp_endpoint, "https://")
    )
    error_message = "n8n_otel_exporter_otlp_endpoint must be a base URL starting with http:// or https:// (n8n appends /v1/traces itself), or null to use n8n's default."
  }
}

variable "n8n_otel_exporter_otlp_headers" {
  description = "Comma-separated list of key=value pairs sent as HTTP headers with each OTLP request (e.g. `authorization=Bearer <token>,x-tenant=acme`). Use this for collector authentication or multi-tenant routing. Maps to N8N_OTEL_EXPORTER_OTLP_HEADERS. Leave null to send no extra headers. Marked sensitive so the value is redacted from CLI and plan output, but it is still a literal value: it is persisted in plaintext in Terraform state, in the Helm release, and, because chart 2.0 renders literal env.shared values into ConfigMap data that the containers load with envFrom, in the n8n env ConfigMap, readable by anyone who can read ConfigMaps in the n8n namespace. For collector credentials, prefer n8n_otel_exporter_otlp_headers_secret_ref, which keeps the value out of Terraform state and the Helm release; the two are mutually exclusive. Ignored when n8n_otel_enabled = false."
  type        = string
  default     = null
  sensitive   = true
}

variable "n8n_otel_exporter_otlp_headers_secret_ref" {
  description = "Existing Kubernetes Secret name and key, in the n8n namespace, holding the OTLP header string (same format as n8n_otel_exporter_otlp_headers, e.g. `authorization=Bearer <token>`). Rendered into env.shared as a secretKeyRef reference for N8N_OTEL_EXPORTER_OTLP_HEADERS, which chart 2.0 places in each n8n container's explicit env list rather than the env ConfigMap. The module only passes the name and key: the value never enters Terraform state or the Helm release. Mutually exclusive with n8n_otel_exporter_otlp_headers. key defaults to \"headers\" when omitted. The module does not verify that the Secret exists or carries the key: a missing key surfaces only as a pod stuck in CreateContainerConfigError. Ignored when n8n_otel_enabled = false."
  type = object({
    name = string
    key  = optional(string)
  })
  default = null

  validation {
    condition     = var.n8n_otel_exporter_otlp_headers_secret_ref != null ? var.n8n_otel_exporter_otlp_headers == null : true
    error_message = "Set at most one of n8n_otel_exporter_otlp_headers and n8n_otel_exporter_otlp_headers_secret_ref: both map to N8N_OTEL_EXPORTER_OTLP_HEADERS."
  }

  validation {
    condition = (
      var.n8n_otel_exporter_otlp_headers_secret_ref == null ? true :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", var.n8n_otel_exporter_otlp_headers_secret_ref.name))
      && length(var.n8n_otel_exporter_otlp_headers_secret_ref.name) <= 253
      && alltrue([
        for label in split(".", var.n8n_otel_exporter_otlp_headers_secret_ref.name) : length(label) <= 63
      ])
    )
    error_message = "n8n_otel_exporter_otlp_headers_secret_ref.name must be a DNS-1123 subdomain of 253 characters or fewer, with every dot-separated label 63 characters or fewer per this module's stricter Secret-name rule: lowercase alphanumerics, hyphens and dots, starting and ending with an alphanumeric (e.g. \"n8n-otel-headers\")."
  }

  validation {
    condition = (
      var.n8n_otel_exporter_otlp_headers_secret_ref == null ? true :
      can(regex("^[-._a-zA-Z0-9]+$", coalesce(var.n8n_otel_exporter_otlp_headers_secret_ref.key, "headers")))
      && length(coalesce(var.n8n_otel_exporter_otlp_headers_secret_ref.key, "headers")) <= 253
      && !contains([".", ".."], coalesce(var.n8n_otel_exporter_otlp_headers_secret_ref.key, "headers"))
      && !startswith(coalesce(var.n8n_otel_exporter_otlp_headers_secret_ref.key, "headers"), "..")
    )
    error_message = "n8n_otel_exporter_otlp_headers_secret_ref.key must be a valid Secret key of 253 characters or fewer: alphanumerics, '-', '_' and '.' only, and not \".\", \"..\" or a name starting with \"..\", which Kubernetes rejects."
  }
}

variable "n8n_otel_exporter_service_name" {
  description = "Value of the service.name resource attribute on exported spans. Maps to N8N_OTEL_EXPORTER_SERVICE_NAME. Leave null to use n8n's default ('n8n'). Set this to differentiate multiple n8n deployments sending traces to the same collector (e.g. 'n8n-prod', 'n8n-staging'). Ignored when n8n_otel_enabled = false."
  type        = string
  default     = null
}

variable "n8n_otel_traces_sample_rate" {
  description = "Fraction of traces to export, between 0 and 1 inclusive. Maps to N8N_OTEL_TRACES_SAMPLE_RATE. n8n uses a trace-ID-ratio sampler, so the same trace ID is either fully sampled or fully dropped across all spans. Leave null to use n8n's default (1.0, every trace exported). Lower for high-volume installs where the collector or backend can't handle every workflow execution as a trace. Ignored when n8n_otel_enabled = false."
  type        = number
  default     = null

  # Ternary rather than `null || numeric_op`, per AGENTS.md's consistency
  # rule for guard-style conditions: the null guard gates the numeric
  # comparison structurally rather than relying on short-circuit evaluation.
  validation {
    condition = var.n8n_otel_traces_sample_rate == null ? true : (
      var.n8n_otel_traces_sample_rate >= 0 && var.n8n_otel_traces_sample_rate <= 1
    )
    error_message = "n8n_otel_traces_sample_rate must be between 0 and 1 inclusive, or null to use n8n's default."
  }
}

variable "n8n_otel_traces_include_node_spans" {
  description = "Whether to emit a node.execute span for each node execution. Maps to N8N_OTEL_TRACES_INCLUDE_NODE_SPANS. Leave null to use n8n's default (true, one span per node per execution). Set to false to export workflow-level spans only, a common volume-reduction lever for workflows with many small nodes. Ignored when n8n_otel_enabled = false."
  type        = bool
  default     = null
}

variable "n8n_otel_traces_inject_outbound" {
  description = "Whether n8n's HTTP-helper-based nodes (HTTP Request and similar) inject W3C traceparent / tracestate headers into outbound requests. Maps to N8N_OTEL_TRACES_INJECT_OUTBOUND. Leave null to use n8n's default (true, propagate context to downstream services). Set to false when calling external systems that misbehave on unexpected headers, or when you don't want trace context leaving your boundary. Ignored when n8n_otel_enabled = false."
  type        = bool
  default     = null
}

variable "n8n_otel_traces_production_only" {
  description = "Whether to export traces for production workflow executions only. Maps to N8N_OTEL_TRACES_PRODUCTION_ONLY. Leave null to use n8n's default (true, only production executions are traced). Set to false to also trace manual/test executions run from the editor, which helps while developing instrumentation but is noisy in production. Ignored when n8n_otel_enabled = false."
  type        = bool
  default     = null
}

variable "n8n_extra_env" {
  description = "Additional environment variables to inject into all n8n pods (main, worker, and webhook-processor) through the chart's env.shared map. Each entry is an object with name and value string attributes. The module merges these in last, so a name that collided with one the module sets itself would silently replace it. To prevent that, and to keep the deployment from breaking, an entry is rejected at plan time when its name collides with a connection, identity, storage, topology, or routing variable the module or the chart manages: any name starting with DB_, QUEUE_, N8N_RUNNERS_, or N8N_ENDPOINT_, plus names like N8N_ENCRYPTION_KEY, N8N_WEBHOOK_URL, and EXECUTIONS_MODE. The chart computes the names it owns from its own values and fails the Helm render when an env map sets one, so this guard moves that failure to plan time. Names n8n has deprecated (N8N_AVAILABLE_BINARY_DATA_MODES, WEBHOOK_URL, OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS, N8N_NATIVE_PYTHON_RUNNER) are rejected too: n8n ignores them and logs a warning on every start. N8N_ENDPOINT_ is reserved because the module hardcodes the path segments n8n serves and then publishes them in n8n_webhook_path_prefixes and n8n_oauth_callback_url, which callers route on their own Ingress; repointing one leaves that routing and those outputs advertising a path n8n no longer answers on. Use the dedicated module inputs for those. Object-storage names (N8N_EXTERNAL_STORAGE_S3_*, AWS_*) are deliberately allowed: the module provisions no bucket and sets none of them, so pointing n8n at your own is a supported configuration rather than a collision. N8N_HOST and N8N_PROTOCOL are no longer reserved: neither the module nor chart 2.0 sets them on a pod. Do not put secret values here: a value is written as a literal into the Helm release, stored in plaintext in Terraform state, and rendered into the n8n env ConfigMap, readable by anyone who can read ConfigMaps in the namespace. Use n8n_extra_env_from_secret, or a *_FILE companion pointing at a mounted Kubernetes secret, or n8n credentials. Values reach the pods through envFrom, so Kubernetes does not expand `$(VAR)` references in them the way it does in a container's env list. Example: [{name = \"N8N_DEFAULT_LOCALE\", value = \"de\"}]."
  type = list(object({
    name  = string
    value = string
  }))
  default  = []
  nullable = false

  validation {
    condition     = alltrue([for e in var.n8n_extra_env : e.name != "" && e.name == trimspace(e.name)])
    error_message = "Each n8n_extra_env entry must have a non-empty name with no leading or trailing whitespace. Whitespace-padded names would bypass the duplicate and module-managed guards while rendering as a distinct, ignored env var."
  }

  validation {
    condition     = length(distinct([for e in var.n8n_extra_env : e.name])) == length(var.n8n_extra_env)
    error_message = "n8n_extra_env contains duplicate names; each environment variable may be set only once."
  }

  validation {
    condition = alltrue([
      for e in var.n8n_extra_env : (
        contains(local.n8n_env_carveouts, e.name) || !(
          contains(local.n8n_managed_env_names, e.name) ||
          anytrue([for p in local.n8n_managed_env_prefixes : startswith(e.name, p)])
        )
      )
    ])
    error_message = "n8n_extra_env must not set module-managed variables. Reserved: any name starting with one of ${join(", ", local.n8n_managed_env_prefixes)} (connection, queue, runner and endpoint-path families), plus the exact names ${join(", ", local.n8n_managed_env_names)}. Exception: the official n8n names in the carve-out list (external Postgres TLS material such as DB_POSTGRESDB_SSL_KEY and its _FILE companion, the DB tuning and ping/recovery families, DB logging, the Redis client TLS/keep-alive names; see n8n_env_carveouts in locals.tf), which neither the module nor the chart writes and which therefore pass. The module merges this input into env.shared last, so a managed name would otherwise be silently replaced, or fail the chart's render where the chart computes it. Use the dedicated module inputs instead: n8n_binary_data_mode and n8n_binary_data_path for N8N_DEFAULT_BINARY_DATA_MODE and N8N_STORAGE_PATH, and the matching typed input elsewhere (n8n_log_level, n8n_metrics_enabled, and so on)."
  }

  validation {
    condition     = !anytrue([for e in var.n8n_extra_env : contains(local.n8n_deprecated_env_names, e.name)])
    error_message = "n8n_extra_env must not set deprecated n8n variables (${join(", ", local.n8n_deprecated_env_names)}). n8n ignores them and logs a deprecation warning on every start; remove the entry. For WEBHOOK_URL, set n8n_webhook_url instead: the module renders it as N8N_WEBHOOK_URL."
  }
}

variable "n8n_extra_env_from_secret" {
  description = "Additional environment variables sourced from keys of existing Kubernetes Secrets, injected into all n8n pods (main, worker, and webhook-processor) alongside n8n_extra_env. Each entry names the environment variable, the Secret, and the key within it, and renders as a secretKeyRef reference in the chart's env.shared map, which chart 2.0 places in each container's explicit env list rather than the env ConfigMap, so only that one key of the Secret is read. This is the input to use for anything sensitive: unlike n8n_extra_env, no value passes through Terraform, so nothing lands in the Helm release or in state, and rotating the value is a Secret edit plus a pod restart rather than an apply. The Secret must already exist in the same namespace as the n8n pods and is neither created nor read by this module, which is what keeps its value out of state; a name or key that does not exist leaves the pods in CreateContainerConfigError rather than failing the apply, because Kubernetes resolves the reference at container start and Helm has already reported success by then. Reserved names are rejected exactly as they are for n8n_extra_env, and a name may not appear in both inputs. Example: [{name = \"N8N_INSTANCE_AI_MODEL_API_KEY\", secret_name = \"ai-assistant-secrets\", secret_key = \"anthropic-api-key\"}]."
  type = list(object({
    name        = string
    secret_name = string
    secret_key  = string
  }))
  default  = []
  nullable = false

  validation {
    condition = alltrue([
      for e in var.n8n_extra_env_from_secret :
      e.name != "" && e.name == trimspace(e.name)
    ])
    error_message = "Each n8n_extra_env_from_secret entry must have a non-empty name with no leading or trailing whitespace. Whitespace-padded names would bypass the duplicate and module-managed guards while rendering as a distinct, ignored env var."
  }

  validation {
    # RFC 1123 subdomain for the Secret name, and the character class the API
    # server accepts for a key. Checked here rather than left to the apply
    # because the reference is resolved at container start: a malformed name
    # produces a stuck pod long after Helm has reported the release installed.
    #
    # Matched label by label rather than as one character class. A single class
    # of [a-z0-9.-] admits "a..b" and "a-.b", which the API server rejects --
    # so the guard would have passed exactly the names it exists to catch.
    condition = alltrue([
      for e in var.n8n_extra_env_from_secret :
      length(e.secret_name) <= 253 &&
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$", e.secret_name)) &&
      can(regex("^[a-zA-Z0-9._-]{1,253}$", e.secret_key))
    ])
    error_message = "Each n8n_extra_env_from_secret entry needs a secret_name that is a valid RFC 1123 subdomain (lowercase alphanumerics, - and ., starting and ending alphanumeric) and a secret_key made only of alphanumerics, -, _ and . (both non-empty)."
  }

  validation {
    condition = alltrue([
      for e in var.n8n_extra_env_from_secret :
      alltrue([for label in split(".", e.secret_name) : length(label) <= 63])
    ])
    error_message = "Every n8n_extra_env_from_secret secret_name must have each dot-separated label 63 characters or fewer, this module's stricter Secret-name label limit."
  }

  validation {
    condition = length(distinct([
      for e in var.n8n_extra_env_from_secret : e.name
    ])) == length(var.n8n_extra_env_from_secret)
    error_message = "n8n_extra_env_from_secret contains duplicate names; each environment variable may be set only once."
  }

  validation {
    # Across the two inputs, not just within this one. Both merge into the same
    # env.shared map, where a repeated name is not an error: the later argument
    # silently wins and the first is discarded, so the caller would get
    # whichever one this module happened to merge second.
    condition = length(setintersection(
      toset([for e in var.n8n_extra_env_from_secret : e.name]),
      toset([for e in var.n8n_extra_env : e.name]),
    )) == 0
    error_message = "n8n_extra_env_from_secret and n8n_extra_env must not set the same variable name. Both merge into env.shared, where the later of the two silently wins, so the winner would be an artifact of merge order rather than a choice. Set each name in exactly one of the two."
  }

  validation {
    condition = alltrue([
      for e in var.n8n_extra_env_from_secret : (
        contains(local.n8n_env_carveouts, e.name) || !(
          contains(local.n8n_managed_env_names, e.name) ||
          anytrue([for p in local.n8n_managed_env_prefixes : startswith(e.name, p)])
        )
      )
    ])
    error_message = "n8n_extra_env_from_secret must not set module-managed variables. Reserved: any name starting with one of ${join(", ", local.n8n_managed_env_prefixes)} (connection, queue, runner and endpoint-path families), plus the exact names ${join(", ", local.n8n_managed_env_names)}. Exception: the official n8n names in the carve-out list (external Postgres TLS material, DB tuning and ping/recovery, DB logging, Redis client TLS/keep-alive; see n8n_env_carveouts in locals.tf), which neither the module nor the chart writes and which therefore pass. The module merges this input into env.shared last, so a managed name would otherwise be silently replaced, or fail the chart's render where the chart computes it. Use the dedicated module inputs instead: n8n_binary_data_mode and n8n_binary_data_path for N8N_DEFAULT_BINARY_DATA_MODE and N8N_STORAGE_PATH, and the matching typed input elsewhere (n8n_log_level, n8n_metrics_enabled, and so on)."
  }

  validation {
    condition     = !anytrue([for e in var.n8n_extra_env_from_secret : contains(local.n8n_deprecated_env_names, e.name)])
    error_message = "n8n_extra_env_from_secret must not set deprecated n8n variables (${join(", ", local.n8n_deprecated_env_names)}). n8n ignores them and logs a deprecation warning on every start; remove the entry. For WEBHOOK_URL, set n8n_webhook_url instead: the module renders it as N8N_WEBHOOK_URL."
  }
}

# ── External Secrets ──────────────────────────────────────────────────────────
# n8n's own External Secrets feature resolves *workflow credential* values from
# an external vault at runtime (Settings -> External Secrets in the n8n UI),
# keeping them out of n8n's Postgres and out from under N8N_ENCRYPTION_KEY.
# This is unrelated to the module's own secrets (DB password, Redis AUTH
# token, encryption key, task runner token, licence key): those stay
# Kubernetes Secrets, unaffected by anything below.
#
# n8n gates the feature behind the feat:externalSecrets licence entitlement
# (@BackendModule in module-registry.ts). Without that entitlement the feature
# is inert regardless of these inputs, so n8n_external_secrets_enabled is an
# explicit opt-out rather than a required guard, and Community-licensed
# deployments can leave both inputs here at their defaults.

variable "n8n_external_secrets_enabled" {
  description = "Whether n8n's own External Secrets module may load. When false, appends \"external-secrets\" to N8N_DISABLED_MODULES, which disables the feature (and its Settings UI) even under a licence that includes it. When true (the default), no env var is emitted and n8n's own default applies: the module stays enabled, but inert on Community licences without the feat:externalSecrets entitlement. This input does not create a vault connection; that remains a manual step in the n8n UI regardless of this setting."
  type        = bool
  default     = true
}

# External secret providers (Vault, Infisical, AWS Secrets Manager, Azure Key
# Vault, GCP Secrets Manager, 1Password) take their connection settings inside
# n8n itself, and n8n gates the feature behind an entitlement this module does
# not supply. The input above is therefore a disable switch, not an enable one.

variable "k8s_capacity_check_enabled" {
  description = "Reads allocatable CPU from the cluster's schedulable nodes at plan time and warns when the autoscaler ceilings add up to more than the cluster can hold. Cordoned nodes and nodes carrying a NoSchedule or NoExecute taint are excluded (PreferNoSchedule still counts), so a cluster with dedicated control planes is not counted at more than its usable size. Advisory only: it never fails a plan, and it stays silent when the cluster reports no schedulable nodes. Set false where the plan runs somewhere the cluster is unreachable or the credentials cannot list nodes cluster-wide (a plan-only CI job is the realistic case), since the node read is an ordinary data source and a failed read fails the plan. Setting false removes the read itself, not just the warning."
  type        = bool
  default     = true
  nullable    = false
}

# ── KEDA: worker pods ─────────────────────────────────────────────────────────

variable "k8s_keda_installed" {
  description = "Attests that the KEDA operator is already installed cluster-wide, which lets the module scale workers on Redis queue depth instead of CPU. Default false: the chart's CPU-based worker HPA scales workers, which lags a burst because queued executions do not raise worker CPU until a worker picks them up. Set true and the chart renders a KEDA ScaledObject bounded by the same n8n_worker_keda_* inputs, and its CPU worker HPA is disabled so the two never both own the worker Deployment. This is an attestation rather than a lookup on purpose: a data source probing for the KEDA CRD resolves at refresh time, which would make the whole scaling branch unknown at plan and defeat the mocked test suite. The module does not install KEDA: it installs no cluster-wide operator it does not own. If this is true and KEDA is absent, what happens depends on what is left of it: with the CRDs gone the Helm release fails on an unknown kind, and with the CRDs still installed but nothing serving them the ScaledObject applies, reports success, and never reconciles, leaving workers pinned at their floor. tests/scripts/smoke-test.sh asserts the ScaledObject's Ready condition for exactly that reason."
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_worker_keda_min_replicas" {
  description = "Minimum worker replicas, including 0. On the KEDA path (k8s_keda_installed = true) KEDA keeps at least this many workers running even when the queue is empty, and at 0 scales the worker Deployment to zero natively, then back up when jobs queue in Redis (cooldown 60s, polling 15s; the first job after a scale-to-zero waits for a worker pod to start). It feeds keda.worker.minReplicaCount, KEDA's own floor, and the CPU HPA's minReplicas off the KEDA path, where the HPA cannot scale to zero, so 0 is rejected there. queueMode.workerReplicaCount is floored at 1 independently of this value (local.n8n_worker_replica_count in scaling.tf): the chart gates the worker Deployment and the worker ScaledObject on `gt workerReplicaCount 0`, so passing 0 through would render neither. The worker Deployment's replica count itself is left to the autoscaler. At 0 the default worker PodDisruptionBudget (n8n_worker_pdb_enabled) selects no pods while workers are scaled down and protects nothing."
  type        = number
  default     = 1
  nullable    = false

  validation {
    condition     = var.n8n_worker_keda_min_replicas <= var.n8n_worker_keda_max_replicas
    error_message = "n8n_worker_keda_min_replicas must not exceed n8n_worker_keda_max_replicas; KEDA rejects a ScaledObject whose minReplicaCount is above its maxReplicaCount."
  }

  validation {
    condition     = var.n8n_worker_keda_min_replicas == floor(var.n8n_worker_keda_min_replicas) && var.n8n_worker_keda_min_replicas >= 0
    error_message = "n8n_worker_keda_min_replicas must be a whole number of replicas, 0 or greater."
  }

  validation {
    # An HPA cannot scale to zero (the API server rejects minReplicas 0
    # without the alpha HPAScaleToZero gate), so 0 is only a floor KEDA can
    # honour. Cross-variable reference, so the ternary guard form AGENTS.md
    # asks for rather than `||`.
    condition     = var.n8n_worker_keda_min_replicas >= 1 ? true : var.k8s_keda_installed
    error_message = "n8n_worker_keda_min_replicas = 0 needs k8s_keda_installed = true. Without KEDA the chart's CPU HPA scales the workers, and an HPA cannot scale to zero: the API server rejects minReplicas 0. Attest KEDA, or use 1 or more."
  }
}

variable "n8n_worker_keda_pause" {
  description = "Pause KEDA autoscaling of the worker Deployment (sets autoscaling.keda.sh/paused on the worker ScaledObject, the chart's keda.worker.pause). While paused, KEDA stops reconciling and workers hold their current replica count, or n8n_worker_keda_paused_replica_count when that is also set. Use for a maintenance window or to drain the queue ahead of a migration without disabling KEDA outright. Requires k8s_keda_installed = true (a plan-time warning fires otherwise: the CPU HPA has no pause). Applies only to the chart's default worker Deployment. The worker Deployment and its ScaledObject always render regardless of n8n_worker_keda_min_replicas, so pause always has a ScaledObject to land on. Sent to the chart only while true, so a caller who never sets it sees no Helm values diff."
  type        = bool
  default     = false
  nullable    = false
}

variable "n8n_worker_keda_paused_replica_count" {
  description = "Replica count the worker Deployment holds while n8n_worker_keda_pause is true (sets autoscaling.keda.sh/paused-replicas, the chart's keda.worker.pausedReplicaCount). Null (the default) freezes workers at whatever count they had when paused. 0 scales workers to zero, e.g. to stop consuming jobs while they queue in Redis ahead of a migration. Ignored, with a plan-time warning, when n8n_worker_keda_pause is false. While paused, an explicit count above n8n_worker_keda_max_replicas replaces that maximum in the plan-time node-capacity and database connection-budget warnings. A null count is assumed to be within the maximum, so workers already held above it when paused are not warned about."
  type        = number
  default     = null

  validation {
    condition     = var.n8n_worker_keda_paused_replica_count == null ? true : (var.n8n_worker_keda_paused_replica_count == floor(var.n8n_worker_keda_paused_replica_count) && var.n8n_worker_keda_paused_replica_count >= 0)
    error_message = "n8n_worker_keda_paused_replica_count must be a whole number of 0 or more, or null to freeze workers at their current count."
  }
}

variable "n8n_worker_keda_max_replicas" {
  description = "Maximum worker replicas KEDA may scale to. Workers compete for the same nodes as the main and webhook pods, and each carries a task runner sidecar, so this ceiling counts against the same cluster CPU budget as the webhook HPA maximum. The capacity check (k8s_capacity_check_enabled) warns when the ceilings outgrow the cluster; see README.md → \"Sizing\"."
  type        = number
  default     = 10
  nullable    = false

  validation {
    condition     = var.n8n_worker_keda_max_replicas == floor(var.n8n_worker_keda_max_replicas) && var.n8n_worker_keda_max_replicas >= 1
    error_message = "n8n_worker_keda_max_replicas must be a whole number of replicas, 1 or greater. KEDA rejects a ScaledObject whose maxReplicaCount is below 1, and a fractional value is not a replica count."
  }
}

variable "n8n_worker_keda_jobs_per_replica" {
  description = "Number of waiting jobs per worker replica used as the KEDA scaling threshold. KEDA targets ceil(queue_depth / jobs_per_replica) replicas."
  type        = number
  default     = 5

  validation {
    condition     = var.n8n_worker_keda_jobs_per_replica == floor(var.n8n_worker_keda_jobs_per_replica) && var.n8n_worker_keda_jobs_per_replica >= 1
    error_message = "n8n_worker_keda_jobs_per_replica must be a whole number of jobs, 1 or greater. KEDA divides the queue depth by this value, so 0 is not a threshold it can act on."
  }
}

# ── Pod DNS ───────────────────────────────────────────────────────────────────

variable "n8n_dns_config" {
  description = <<-EOT
    Pod-level DNS settings applied to the main, worker and webhook-processor
    pods (the chart's top-level dnsConfig, rendered into all three pod specs).
    Defaults to null, which omits the block entirely and leaves Kubernetes'
    defaults in place, so this is a no-op unless set.

    Kubernetes injects `options ndots:5` plus the cluster's search domains into
    every pod. A name with FEWER than 5 dots is tried against every search
    domain BEFORE being tried as written, so any in-cluster or external
    endpoint with 4 dots or fewer costs up to five DNS queries per lookup
    instead of one. Setting `options = [{ name = "ndots", value = "1" }]` makes
    any name containing at least one dot resolve directly, cutting DNS volume
    roughly 5x; this module addresses every in-cluster dependency by FQDN
    already, so that trade is safe here. A bare single-label name (0 dots)
    still uses the search path unchanged.

    Example:

      n8n_dns_config = {
        options = [{ name = "ndots", value = "1" }]
      }

    nameservers and searches are rarely needed on top of ndots, and are
    offered because the chart's dnsConfig accepts them: they replace rather
    than extend the cluster's own values.
  EOT

  type = object({
    nameservers = optional(list(string))
    searches    = optional(list(string))
    options = optional(list(object({
      name  = string
      value = optional(string)
    })))
  })
  default = null

  validation {
    condition = var.n8n_dns_config == null ? true : (
      length(coalesce(var.n8n_dns_config.nameservers, [])) <= 3
    )
    error_message = "n8n_dns_config.nameservers accepts at most 3 entries: the Kubernetes pod spec rejects more, and the kubelet reports it as a pod-level validation failure rather than a Helm error, which is slow to diagnose."
  }

  validation {
    condition = var.n8n_dns_config == null ? true : alltrue([
      for ns in coalesce(var.n8n_dns_config.nameservers, []) :
      can(cidrhost("${ns}/32", 0)) || can(cidrhost("${ns}/128", 0))
    ])
    error_message = "n8n_dns_config.nameservers entries must each be a plain IPv4 or IPv6 address, without a port, prefix length or hostname. The Kubernetes API server validates each entry as an IP at admission, so a malformed one otherwise surfaces as a rejected pod spec rather than a Helm error."
  }

  validation {
    condition = var.n8n_dns_config == null ? true : (
      length(coalesce(var.n8n_dns_config.searches, [])) <= 32 &&
      length(join(" ", coalesce(var.n8n_dns_config.searches, []))) <= 2048
    )
    error_message = "n8n_dns_config.searches accepts at most 32 entries totalling 2048 characters (the API server measures the list joined by single spaces, as counted here). Clusters older than 1.26, where the ExpandedDNSConfig feature gate was still off by default, cap this far lower at 6 entries and 256 characters, so stay under those if you target one."
  }

  validation {
    condition = var.n8n_dns_config == null ? true : alltrue([
      for s in coalesce(var.n8n_dns_config.searches, []) :
      s == "." || (
        length(trimsuffix(s, ".")) <= 253 &&
        can(regex("^_?[a-z0-9]([-_a-z0-9]*[a-z0-9])?(\\._?[a-z0-9]([-_a-z0-9]*[a-z0-9])?)*\\.?$", s))
      )
    ])
    error_message = "n8n_dns_config.searches entries must each be a lowercase RFC 1123 subdomain of at most 253 characters, with underscores permitted and a bare \".\" or a single trailing dot accepted. This matches Kubernetes' relaxed search-path validation (RelaxedDNSSearchValidation, on by default since 1.33); clusters on 1.32 or older validate strictly at admission and additionally reject \".\" and any underscore, so avoid both if you target one."
  }

  validation {
    condition = var.n8n_dns_config == null ? true : alltrue([
      for s in coalesce(var.n8n_dns_config.searches, []) :
      alltrue([for label in split(".", trimsuffix(s, ".")) : length(label) <= 63])
    ])
    error_message = "n8n_dns_config.searches entries must have each dot-separated label 63 characters or fewer, the DNS label limit."
  }

  validation {
    # Nested ternaries, the repo's guard shape (see AGENTS.md), rather than
    # chaining && across a null option.value: ndots is the one option glibc
    # treats specially, and a malformed value does not fail resolution, it
    # falls back silently to glibc's own default of 1.
    condition = var.n8n_dns_config == null ? true : alltrue([
      for o in coalesce(var.n8n_dns_config.options, []) :
      o.name != "ndots" ? true : (
        o.value == null ? false : (
          can(regex("^[0-9]+$", o.value)) ? tonumber(o.value) <= 15 : false
        )
      )
    ])
    error_message = "n8n_dns_config: the ndots option must carry a whole number between 0 and 15, written as a string (\"1\", not \"1.5\"). glibc parses ndots with strtol and silently ignores a fractional, non-numeric or out-of-range value, falling back to its default of 1, which looks like the setting worked while leaving resolution behaviour unchanged."
  }
}
