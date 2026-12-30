#!/usr/bin/env bash
# check-n8n-chart.sh: render this module's own values tree through the
# pinned n8n Helm chart, offline.
#
# terraform test (tests/defaults.tftest.hcl) runs against the mocked
# providers, so it can pin the SHAPE of local.k8s_values_final at plan time,
# but it never calls Helm: helm_release.values is unknown under plan-time
# mocks (AGENTS.md), so nothing in the mocked suite can say whether the real
# chart actually does what the module's values ask for. This script closes
# that gap without a cluster: `terraform console` evaluates the real locals
# against an empty, throwaway state, and `helm template`/`helm pull` render
# the real chart from the result.
#
# Chart 2.0 delivers every n8n environment variable through ConfigMaps that
# the containers load with envFrom: one shared by main, worker and webhook
# processor, one per component, and one for the task-runner sidecar. Only a
# value read from a Secret stays in a container's own env list. So these
# checks read the rendered ConfigMaps rather than Deployment env lists. Each
# scenario is rendered once, every manifest is decoded into one JSON array
# (terraform's own yamldecode does the work, so no YAML parser is needed),
# and each check is a jq filter over that array.
#
# The chart's schema rejects keys it does not know, and its n8n.validate
# helper rejects an env map that sets a variable the chart sets. A scenario
# the chart refuses therefore fails here with the chart's own message, which
# is how a retired values key or an env-name clash shows up.
#
# Requires: terraform (initialized with `terraform init -backend=false` at
# the module root first), the exact Helm version in HELM_VERSION in
# .github/workflows/terraform-tests.yml, jq, and openssl (used to generate a
# throwaway CA certificate for the postgres TLS scenario). No cluster,
# no credentials, no plan or apply.
#
# N8N_CHART_DIR: render a local chart checkout instead of `helm pull`-ing the
# pinned n8n_chart_version. Useful against a chart still in review. The
# pinned-appVersion assertion is skipped then: there is no release to
# compare it against. A relative path is resolved against the directory the
# script is invoked from, not the repo.
#
# KEEP_TMP=1: keep the rendered values and manifests (one JSON file per
# scenario) and print where they are, to inspect a failing check.
#
# CI runs this as the helm-render job (Helm at HELM_VERSION in
# .github/workflows/terraform-tests.yml), so a values key the pinned chart's
# strict schema rejects fails the pull request. A new input that adds or
# reshapes chart keys needs a scenario here.
#
# Usage: tests/scripts/check-n8n-chart.sh

# shellcheck disable=SC2016 # every $name in a single-quoted jq filter is jq's variable, not a bash expansion
set -euo pipefail
if [[ -n "${N8N_CHART_DIR:-}" ]]; then
  chart_dir_abs="$(cd "$N8N_CHART_DIR" 2>/dev/null && pwd)" || { echo "N8N_CHART_DIR not found: $N8N_CHART_DIR" >&2; exit 1; }
  N8N_CHART_DIR="$chart_dir_abs"
fi
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

for tool in terraform helm jq openssl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "Required tool missing: $tool" >&2; exit 1; }
done

WORKFLOW=".github/workflows/terraform-tests.yml"
PINNED_HELM="$(sed -n 's/^[[:space:]]*HELM_VERSION:[[:space:]]*"\([^"]*\)".*/\1/p' "$WORKFLOW" | head -1)"
if [[ -z "$PINNED_HELM" ]]; then
  echo "Could not read HELM_VERSION from $WORKFLOW" >&2
  exit 1
fi
INSTALLED_HELM="$(helm version --short 2>/dev/null | sed 's/+.*//')" || {
  echo "Could not determine the installed Helm version" >&2
  exit 1
}
if [[ "$INSTALLED_HELM" != "$PINNED_HELM" ]]; then
  echo "Helm version mismatch: installed $INSTALLED_HELM, CI pins $PINNED_HELM in $WORKFLOW" >&2
  exit 1
fi

tmp=$(mktemp -d)
if [[ "${KEEP_TMP:-}" == 1 ]]; then
  echo "KEEP_TMP=1: rendered scenarios stay in $tmp" >&2
else
  trap 'rm -rf "$tmp"' EXIT
fi

FAIL=0
pass() { echo "PASS: $1"; }
fail() {
  echo "FAIL: $1" >&2
  FAIL=1
}

# A fixed, valid 64-hex-char key, exactly the shape
# random_id.n8n_encryption_key (byte_length = 32) always produces, so the
# console evaluates local.k8s_values_final without needing that resource to
# exist in state.
FAKE_KEY="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

console() {
  # grep -v blank | tail -1: the kubernetes provider can emit a deprecation
  # warning to stdout ahead of the actual result (AGENTS.md documents why
  # this module still uses the unversioned kubernetes_secret resources).
  # terraform console has no flag to suppress or redirect warnings away from
  # stdout, and every expression evaluated here is a single-line
  # jsonencode(...)/string result, so the last non-blank line is always the
  # real value regardless of how many warning blocks precede it.
  terraform console -no-color -state="$tmp/terraform.tfstate" \
    -var='n8n_domain=n8n.test.example.com' \
    -var="n8n_encryption_key=$FAKE_KEY" \
    -var='postgres_backend=external' -var='db_host=db.test.example.com' -var='db_password=test' \
    -var='redis_backend=external' -var='redis_host=redis.test.example.com' \
    "$@" | grep -v '^[[:space:]]*$' | tail -1
}

# $1: output file, $2+: extra console args. Writes this module's real
# local.k8s_values_final to $1 as JSON.
# console prints an expression's HCL representation, so a string result comes
# back double-quoted and escaped (it's printing the JSON text AS a string
# literal). jq -r . unwraps that one layer, leaving the real JSON.
render_values() {
  local out="$1"
  shift
  console "$@" <<<'nonsensitive(jsonencode(local.k8s_values_final))' | jq -r . >"$out"
}

# $1: a rendered multi-document YAML manifest file -> prints one JSON array
# with an element per document. helm separates documents with a "---" line;
# the leading newline lets the first one match the same separator, and a
# document holding only comments is dropped.
yaml_docs() {
  console <<<'jsonencode([for d in split("\n---\n", "\n${file("'"$1"'")}") : yamldecode(d) if trimspace(d) != ""])' | jq -r .
}

# ── Chart ─────────────────────────────────────────────────────────────────────
chart_version=$(console <<<'var.n8n_chart_version' | tr -d '"')
if [[ -n "${N8N_CHART_DIR:-}" ]]; then
  chart_dir="$N8N_CHART_DIR"
  chart_version="local $(sed -n 's/^version:[[:space:]]*"\{0,1\}\([^"[:space:]]*\)"\{0,1\}.*/\1/p' "$chart_dir/Chart.yaml" | head -1)"
else
  chart_repository=$(console <<<'var.n8n_chart_repository' | tr -d '"')
  # helm pull takes a bare <repo>/<chart> reference only for OCI registries; an
  # https:// chart repository would need `--repo <url> n8n` instead.
  # n8n_chart_repository accepts both schemes (chart-values-diff.sh documents
  # and enforces the same split), so fail clearly here too rather than let helm
  # produce a confusing raw error if the default ever moves to an https mirror.
  case "$chart_repository" in
    oci://*) ;;
    *)
      echo "check-n8n-chart.sh only supports oci:// chart repositories; n8n_chart_repository's default is $chart_repository" >&2
      exit 1
      ;;
  esac
  helm pull "$chart_repository/n8n" --version "$chart_version" --untar --untardir "$tmp"
  chart_dir="$tmp/n8n"
fi

app_version=$(sed -n 's/^appVersion:[[:space:]]*"\{0,1\}\([^"[:space:]]*\)"\{0,1\}.*/\1/p' "$chart_dir/Chart.yaml" | head -1)
echo "Chart $chart_version, appVersion $app_version" >&2

# The chart's appVersion (3.4.1) is a number several comments and docs cite
# as "what an unset n8n_image_tag resolves to". n8n_image_tag's own default
# is pinned separately and may sit above or below it. A chart bump that moves
# appVersion needs those citations reviewed, not auto-updated.
if [[ -z "${N8N_CHART_DIR:-}" && "$app_version" != "3.4.1" ]]; then
  fail "chart $chart_version ships appVersion=$app_version, expected 3.4.1; review every comment/doc citing 3.4.1"
fi

# A few names the module owns, read from the locals themselves rather than
# copied here, so a rename cannot leave a check passing against a stale name.
# terraform console evaluates one line at a time, so this stays on one line.
module_locals=$(console <<<'jsonencode({routed = sort(local.n8n_chart_routed_webhook_prefixes), token_secret = local.n8n_task_runner_token_secret_name, binary_cm = local.n8n_binary_data_config_map_name, deprecated = local.n8n_deprecated_env_names})' | jq -r .)
routed_prefixes=$(jq -c .routed <<<"$module_locals")
token_secret=$(jq -r .token_secret <<<"$module_locals")
binary_cm=$(jq -r .binary_cm <<<"$module_locals")
deprecated_names=$(jq -c .deprecated <<<"$module_locals")

# ── Checks ────────────────────────────────────────────────────────────────────
# Helpers every filter can call. `.` is the scenario's JSON array of
# manifests, so a filter starts from the root and the helpers read it.
#   cm(name)       the data of that ConfigMap ({} when there is none)
#   dep(name)      that Deployment
#   ctr(dep; name) that container of the Deployment
#   objs(kind)     every object of that kind
#   pods           the three n8n Deployments (each holds a container of its
#                  own name; the worker also holds the task-runner sidecar)
#   env_names(all) one entry per variable a container defines, from its own
#                  env list and from every ConfigMap its envFrom loads
# `$v` is the module's values tree for the scenario.
JQ_LIB='
def cm($n): ([.[] | select(.kind == "ConfigMap" and .metadata.name == $n) | .data // {}] | add) // {};
def dep($n): ([.[] | select(.kind == "Deployment" and .metadata.name == $n)] | first) // {};
def ctr($d; $c): ([dep($d).spec.template.spec.containers[]? | select(.name == $c)] | first) // {};
def objs($k): [.[] | select(.kind == $k)];
def pods: ["n8n-main", "n8n-worker", "n8n-webhook-processor"];
def env_names($all): [(.env[]? | .name), (.envFrom[]?.configMapRef.name as $n | ($all | cm($n)) | keys[])];
'

# $1: scenario name, $2+: extra console args. Renders the module's values for
# the scenario, runs the real chart over them, and decodes every manifest
# into $tmp/<scenario>.json. A scenario the chart refuses, or one that lacks
# the objects every scenario has (which would let a check that asserts an
# absence pass for nothing), is reported once and its checks are skipped.
# Every accepted scenario also gets the env-uniqueness invariant below.
scenario() {
  local name="$1"
  shift
  render_values "$tmp/$name.values.json" "$@"
  if ! helm template n8n "$chart_dir" -f "$tmp/$name.values.json" >"$tmp/$name.yaml" 2>"$tmp/$name.err"; then
    fail "$name: chart $chart_version refused the module's values: $(sed 's/^Error: //' "$tmp/$name.err")"
    : >"$tmp/$name.rejected"
    return 0
  fi
  yaml_docs "$tmp/$name.yaml" >"$tmp/$name.json"
  if ! jq -e "$JQ_LIB"'
      (objs("Deployment") | map(.metadata.name) | sort) == (pods | sort)
      and ([objs("ConfigMap")[].metadata.name] | contains(["n8n", "n8n-main", "n8n-worker", "n8n-webhook-processor"]))
    ' "$tmp/$name.json" >/dev/null; then
    fail "$name: the render lacks the three n8n Deployments or their ConfigMaps, so its checks would pass for nothing"
    : >"$tmp/$name.rejected"
    return 0
  fi
  check_env_unique "$name"
}

# check <scenario> <statement> <jq filter> [jq args...]: PASS when the filter
# is truthy over the scenario's manifests.
check() {
  local scenario="$1" statement="$2" filter="$3"
  shift 3
  [[ -e "$tmp/$scenario.rejected" ]] && return 0
  if jq -e --slurpfile v "$tmp/$scenario.values.json" "$@" "$JQ_LIB $filter" "$tmp/$scenario.json" >/dev/null; then
    pass "$scenario: $statement"
  else
    fail "$scenario: $statement"
  fi
}

# check_none <scenario> <statement> <jq filter producing an array>: PASS when
# the array is empty, FAIL printing what it holds.
check_none() {
  local scenario="$1" statement="$2" filter="$3" found
  shift 3
  [[ -e "$tmp/$scenario.rejected" ]] && return 0
  found=$(jq -c --slurpfile v "$tmp/$scenario.values.json" "$@" "$JQ_LIB $filter" "$tmp/$scenario.json")
  if [[ "$found" == "[]" ]]; then
    pass "$scenario: $statement"
  else
    fail "$scenario: $statement (found: $found)"
  fi
}

# The invariant that makes "exactly one source" a property of every scenario:
# no container gets one variable from two places (its env list and a
# ConfigMap, or two ConfigMaps). Kubernetes resolves that silently, last
# source wins, which is the failure the module's reserved-name lists exist to
# prevent and the one that once wedged every helm upgrade.
check_env_unique() {
  check_none "$1" "no container gets one environment variable from two sources" '
    . as $all
    | [.[] | select(.kind == "Deployment") | .metadata.name as $d | .spec.template.spec.containers[] as $c
       | $c | env_names($all) | group_by(.)[] | select(length > 1) | "\($d)/\($c.name): \(.[0])"]'
}

# ── Default values ────────────────────────────────────────────────────────────
# The module's defaults: queue mode with the in-cluster-style external
# backends the console flags above stand in for, an Ingress, the CPU worker
# HPA (no KEDA), task runners on.
scenario default

check default "the values tree is the shape the checks below assume (one main, no main HPA, no PDB asked for)" \
  '$v[0] | .replicaCount == 1 and .hpa.main.enabled == false and .pdb.enabled == false'

# Every n8n process loads the shared ConfigMap and its own; the sidecar loads
# only its own, so nothing set for n8n reaches the runner.
check default "main, worker and webhook processor load the shared ConfigMap and their own through envFrom" \
  '[pods[] as $p | [ctr($p; $p).envFrom[]?.configMapRef.name]] == [["n8n", "n8n-main"], ["n8n", "n8n-worker"], ["n8n", "n8n-webhook-processor"]]'
check default "the task-runner sidecar loads only n8n-task-runner through envFrom" \
  '[ctr("n8n-worker"; "task-runner").envFrom[]?.configMapRef.name] == ["n8n-task-runner"]'

# Chart 2.0 reads one key from the core Secret, N8N_ENCRYPTION_KEY. The
# module's Secret still carries N8N_HOST, N8N_PORT and N8N_PROTOCOL for a
# rollback to chart 1.x, but chart 2.0 never reads them: it sets N8N_PORT
# itself, from service.port, and no pod gets N8N_HOST or N8N_PROTOCOL from the
# chart or from the module.
check default "every n8n container reads N8N_ENCRYPTION_KEY from the core Secret and nothing else from it" \
  '. as $all | all(pods[]; . as $p | [($all | ctr($p; $p)).env[]? | select(.valueFrom.secretKeyRef.name == $v[0].secretRefs.existingSecret) | [.name, .valueFrom.secretKeyRef.key]] == [["N8N_ENCRYPTION_KEY", "N8N_ENCRYPTION_KEY"]])'
check_none default "no container loads a whole Secret, and no ConfigMap or env list carries N8N_HOST or N8N_PROTOCOL" \
  '[(objs("ConfigMap")[] | select(.data | has("N8N_HOST") or has("N8N_PROTOCOL")) | .metadata.name),
    (objs("Deployment")[].spec.template.spec.containers[] | (.envFrom[]? | select(.secretRef != null) | .secretRef.name), (.env[]? | select(.name == "N8N_HOST" or .name == "N8N_PROTOCOL") | .name))]'
check default "no pod mounts the ServiceAccount token (chart 2.0 default) and the chart renders no Role or RoleBinding" \
  '([pods[] as $p | dep($p).spec.template.spec.automountServiceAccountToken] == [false, false, false]) and (objs("Role") + objs("RoleBinding") | length == 0)'

# Worker health probes (redis.healthCheck.enabled is true by default): the
# worker's own /healthz endpoints, with a startup probe that holds liveness
# off until the migrations that run at start have finished.
check default "the worker serves its health endpoint (QUEUE_HEALTH_CHECK_ACTIVE in the n8n-worker ConfigMap)" \
  'cm("n8n-worker") | .QUEUE_HEALTH_CHECK_ACTIVE == "true" and .QUEUE_HEALTH_CHECK_PORT == "5678"'
check default "the worker probes are httpGet: readiness /healthz/readiness, liveness and startup /healthz" \
  'ctr("n8n-worker"; "n8n-worker") | [.readinessProbe.httpGet.path, .livenessProbe.httpGet.path, .startupProbe.httpGet.path] == ["/healthz/readiness", "/healthz", "/healthz"]'

# Task runner sidecar: chart 2.0 adds it to worker pods only in queue mode
# (main stays free of it: n8n runs every execution on workers), mounts the
# launcher config the module renders, and reads the token from the module's
# own Secret on both sides of the broker connection.
check default "the task-runner sidecar runs on worker pods only" \
  '[pods[] as $p | [dep($p).spec.template.spec.containers[].name]] == [["n8n-main"], ["n8n-worker", "task-runner"], ["n8n-webhook-processor"]]'
check default "the sidecar mounts the module launcher config (taskRunners.customConfig) at /etc/n8n-task-runners.json" \
  '(ctr("n8n-worker"; "task-runner").volumeMounts | map(select(.mountPath == "/etc/n8n-task-runners.json" and .subPath == "n8n-task-runners.json" and .readOnly == true) | .name)) == ["task-runner-config"]
   and ([dep("n8n-worker").spec.template.spec.volumes[] | select(.name == "task-runner-config") | .configMap.name] == [$v[0].taskRunners.customConfig.configMapName])'
check default "the worker and its sidecar read N8N_RUNNERS_AUTH_TOKEN from the module token Secret; main and webhook pods hold none" \
  '[ctr("n8n-worker"; "n8n-worker"), ctr("n8n-worker"; "task-runner") | [.env[]? | select(.name == "N8N_RUNNERS_AUTH_TOKEN") | .valueFrom.secretKeyRef] == [{"name": $token, "key": "N8N_RUNNERS_AUTH_TOKEN"}]] == [true, true]
   and ([ctr("n8n-main"; "n8n-main"), ctr("n8n-webhook-processor"; "n8n-webhook-processor") | [.env[]? | select(.name == "N8N_RUNNERS_AUTH_TOKEN")] | length] == [0, 0])' \
  --arg token "$token_secret"
check default "the sidecar ConfigMap carries the broker address and the launcher idle shutdown (n8n_task_runner_auto_shutdown_timeout)" \
  'cm("n8n-task-runner") | .N8N_RUNNERS_TASK_BROKER_URI == "http://127.0.0.1:5679" and .N8N_RUNNERS_AUTO_SHUTDOWN_TIMEOUT == ($v[0].taskRunners.launcher.autoShutdownTimeout | tostring)'

# Replica ownership: an autoscaler owns a Deployment's replicas, and chart
# >= 1.13.0 (n8n-io/n8n-hosting#201) leaves spec.replicas off then, so the
# first `helm upgrade` onto a chart that does this resets the live count to
# Kubernetes' own default of 1 until the autoscaler restores it. Without
# KEDA the worker and the webhook processor each get the chart's own CPU HPA.
check default "main keeps spec.replicas = 1, while the worker and webhook Deployments leave it to their chart HPAs" \
  '(dep("n8n-main").spec.replicas == 1) and ([dep("n8n-worker"), dep("n8n-webhook-processor") | .spec | has("replicas")] == [false, false])'
check default "the chart renders a CPU HPA for the worker and one for the webhook processor, and no ScaledObject" \
  '([objs("HorizontalPodAutoscaler")[] | [.metadata.name, .spec.scaleTargetRef.name]] | sort) == [["n8n-webhook-processor", "n8n-webhook-processor"], ["n8n-worker", "n8n-worker"]] and (objs("ScaledObject") | length == 0)'

# Image: the module pins n8n_image_tag, and the sidecar follows the n8n tag
# unless n8n_task_runner_image_tag says otherwise.
check default "n8n and the runner sidecar run the pinned n8n_image_tag" \
  '[pods[] as $p | ctr($p; $p).image] == ["docker.n8n.io/n8nio/n8n:" + $v[0].image.tag, "docker.n8n.io/n8nio/n8n:" + $v[0].image.tag, "docker.n8n.io/n8nio/n8n:" + $v[0].image.tag]
   and (ctr("n8n-worker"; "task-runner").image == "n8nio/runners:" + $v[0].image.tag)'

# Webhook and editor URLs: chart 2.0 renders N8N_WEBHOOK_URL (n8n deprecated
# WEBHOOK_URL as of n8n 2.35.0) and N8N_EDITOR_BASE_URL from webhook.url and
# editor.url, which the module always sets. They are in the shared ConfigMap,
# so main, worker and webhook processor all see them.
check default "N8N_WEBHOOK_URL and N8N_EDITOR_BASE_URL come from webhook.url and editor.url, in the shared ConfigMap" \
  'cm("n8n") | .N8N_WEBHOOK_URL == "https://n8n.test.example.com" and .N8N_EDITOR_BASE_URL == "https://n8n.test.example.com"'
check_none default "no ConfigMap carries the deprecated WEBHOOK_URL" \
  '[.[] | select(.kind == "ConfigMap") | select(.data | has("WEBHOOK_URL")) | .metadata.name]'

# Webhook routing: the chart's own webhook Ingress routes the prefixes in
# locals.tf n8n_chart_routed_webhook_prefixes (/mcp since 1.16.0), and
# kubernetes_ingress_v1.n8n_webhook_supplementary routes the rest, today the
# Slack and Telegram HITL callbacks. Both directions matter: a dropped prefix
# goes unrouted, and a newly chart-routed one is routed twice. Compared
# against the local itself, not a literal copy of it, so a chart bump that
# moves the chart's routed set cannot leave this check passing against a
# stale expectation.
check default "the chart's webhook Ingress routes exactly local.n8n_chart_routed_webhook_prefixes, all to the webhook processor" \
  '[objs("Ingress")[] | select(.metadata.name == "n8n-webhook-processor") | .spec.rules[].http.paths[] | select(.backend.service.name == "n8n-webhook-processor") | .path | sub("/$"; "")] | sort == $routed' \
  --argjson routed "$routed_prefixes"
check default "the chart's webhook Ingress sends nothing else anywhere, and the editor Ingress sends / to main" \
  '([objs("Ingress")[] | select(.metadata.name == "n8n-webhook-processor") | .spec.rules[].http.paths[]] | length) == ($routed | length)
   and ([objs("Ingress")[] | select(.metadata.name == "n8n-main") | .spec.rules[].http.paths[] | [.path, .backend.service.name]] == [["/", "n8n-main"]])' \
  --argjson routed "$routed_prefixes"

# Proxy hops: with an Ingress the chart sets N8N_PROXY_HOPS = 1 itself on main
# and the webhook processors and refuses it in an env map, so the module sends
# the value as chartEnvOverrides.shared (applied to those two ConfigMaps) and
# adds env.worker for the workers the chart leaves out.
check default "with an Ingress, N8N_PROXY_HOPS is in the main, webhook-processor and worker ConfigMaps, not the shared one" \
  '[cm("n8n-main").N8N_PROXY_HOPS, cm("n8n-webhook-processor").N8N_PROXY_HOPS, cm("n8n-worker").N8N_PROXY_HOPS, (cm("n8n") | has("N8N_PROXY_HOPS"))] == ["1", "1", "1", false]'

# Execution pruning: the chart renders it into the main and worker ConfigMaps.
# At the defaults the three cadence inputs are omitted from the values, so the
# chart's own defaults (1 h buffer, 15 min and 60 min intervals) must still
# reach the pods.
check default "pruning is on and the chart's cadence defaults reach the main and worker ConfigMaps" \
  '[cm("n8n-main"), cm("n8n-worker") | [.EXECUTIONS_DATA_PRUNE, .EXECUTIONS_DATA_HARD_DELETE_BUFFER, .EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL, .EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL]] == [["true", "1", "15", "60"], ["true", "1", "15", "60"]]'

# Concurrency: without n8n_worker_concurrency the worker carries no
# --concurrency flag (n8n's own default of 10 applies), and without
# n8n_execution_concurrency_limit no ConfigMap or env list sets
# N8N_CONCURRENCY_PRODUCTION_LIMIT.
check default "the worker starts with no --concurrency flag" \
  'ctr("n8n-worker"; "n8n-worker").args == ["worker"]'
check_none default "no ConfigMap or env list sets N8N_CONCURRENCY_PRODUCTION_LIMIT" \
  '[(objs("ConfigMap")[] | select(.data | has("N8N_CONCURRENCY_PRODUCTION_LIMIT")) | .metadata.name),
    (objs("Deployment")[].spec.template.spec.containers[].env[]? | select(.name == "N8N_CONCURRENCY_PRODUCTION_LIMIT") | .name)]'

# n8n_task_runner_timeout is null by default: n8n's own 60 seconds applies
# (n8n 3.x), so the name is in no ConfigMap at all.
check_none default "N8N_RUNNERS_TASK_TIMEOUT is in no ConfigMap while n8n_task_runner_timeout is null" \
  '[.[] | select(.kind == "ConfigMap") | select(.data | has("N8N_RUNNERS_TASK_TIMEOUT")) | .metadata.name]'

# Postgres TLS without a CA: the module owns both names in env.shared and the
# chart computes neither (database.ssl.enabled is off), so the shared
# ConfigMap carries one of each and no CA.
check default "DB_POSTGRESDB_SSL_ENABLED and DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED come from env.shared, with no CA" \
  'cm("n8n") | .DB_POSTGRESDB_SSL_ENABLED == "true" and .DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED == "false" and (has("DB_POSTGRESDB_SSL_CA") | not)'

check_none default "no NetworkPolicy is rendered while n8n_network_policy_enabled is false" \
  '[objs("NetworkPolicy")[] | .metadata.name]'
check_none default "no QUEUE_BULL_REDIS_TLS is set for a plaintext Redis" \
  '[.[] | select(.kind == "ConfigMap") | select(.data | has("QUEUE_BULL_REDIS_TLS")) | .metadata.name]'

# ── PDB ───────────────────────────────────────────────────────────────────────
# Chart 1.16.0 gates templates/pdb.yaml on main running more than one replica
# (n8n-io/n8n-hosting#228) and chart 2.0 keeps that gate. This module always
# sets replicaCount = 1 and hpa.main.enabled = false, so the object must not
# render even when n8n_main_pdb_enabled = true asks for it.
scenario pdb -var=n8n_main_pdb_enabled=true
check pdb "n8n_main_pdb_enabled = true reaches pdb.enabled in the values tree (so the absence below is not vacuous)" \
  '$v[0].pdb.enabled == true'
check_none pdb "chart renders no PodDisruptionBudget for this module's single-replica main" \
  '[objs("PodDisruptionBudget")[] | .metadata.name]'

# ── KEDA ──────────────────────────────────────────────────────────────────────
# With k8s_keda_installed the worker scales on queue depth: a ScaledObject
# replaces the CPU HPA and the Deployment leaves spec.replicas to it. The
# webhook processors stay off the chart's KEDA path (queue depth is the wrong
# signal for an HTTP ingest tier), and the chart's own webhook HPA is off, so
# only the module's HPA (scaling.tf) scales them.
scenario keda -var=k8s_keda_installed=true
check keda "the worker Deployment leaves spec.replicas to KEDA" \
  'dep("n8n-worker").spec | has("replicas") | not'
check keda "a worker ScaledObject triggers on both Bull lists the module names, within the module's replica bounds" \
  '[objs("ScaledObject")[] | select(.spec.scaleTargetRef.name == "n8n-worker") | [.spec.minReplicaCount, .spec.maxReplicaCount, ([.spec.triggers[] | select(.type == "redis") | .metadata.listName] | sort)]]
   == [[$v[0].keda.worker.minReplicaCount, $v[0].keda.worker.maxReplicaCount, ([$v[0].keda.worker.triggers[].metadata.listName] | sort)]]
   and ($v[0].keda.worker.triggers | length == 2)'
check_none keda "the chart renders no HPA of its own on the KEDA path (the module's webhook HPA is a separate resource)" \
  '[objs("HorizontalPodAutoscaler")[] | .metadata.name]'

# Worker floor of 0 and pause. The chart gates the worker Deployment and the
# worker ScaledObject on workerReplicaCount > 0, so the module floors
# queueMode.workerReplicaCount at 1 while keda.worker.minReplicaCount keeps the
# raw 0: both objects must still render, with KEDA's own floor at 0. With pause
# on, the ScaledObject must carry autoscaling.keda.sh/paused and paused-replicas,
# which proves keda.worker.pause and pausedReplicaCount reach the chart under
# those names; with it off, neither annotation may render.
scenario keda-floor-zero -var=k8s_keda_installed=true -var=n8n_worker_keda_min_replicas=0
check keda-floor-zero "a worker Deployment and a ScaledObject with minReplicaCount 0 render, and neither pause annotation does" \
  '(dep("n8n-worker").kind == "Deployment")
   and ([objs("ScaledObject")[] | select(.spec.scaleTargetRef.name == "n8n-worker") | [.spec.minReplicaCount, ((.metadata.annotations // {}) | has("autoscaling.keda.sh/paused") or has("autoscaling.keda.sh/paused-replicas"))]] == [[0, false]])'
scenario keda-paused -var=k8s_keda_installed=true -var=n8n_worker_keda_min_replicas=0 -var=n8n_worker_keda_pause=true -var=n8n_worker_keda_paused_replica_count=2
check keda-paused "n8n_worker_keda_pause renders autoscaling.keda.sh/paused and paused-replicas on the worker ScaledObject, beside a Deployment and a minReplicaCount of 0" \
  '(dep("n8n-worker").kind == "Deployment")
   and ([objs("ScaledObject")[] | select(.spec.scaleTargetRef.name == "n8n-worker") | [.spec.minReplicaCount, .metadata.annotations["autoscaling.keda.sh/paused"], .metadata.annotations["autoscaling.keda.sh/paused-replicas"]]] == [[0, "true", "2"]])'

# ── No Ingress ────────────────────────────────────────────────────────────────
# Without an Ingress or route the chart computes no N8N_PROXY_HOPS, so the
# module's value rides env.shared to every pod, and the webhook and editor
# URLs, which the module always sets, are still in the shared ConfigMap.
scenario no-ingress -var=create_ingress=false -var=n8n_proxy_hops=2
check_none no-ingress "the chart renders no Ingress" '[objs("Ingress")[] | .metadata.name]'
check no-ingress "N8N_PROXY_HOPS = 2 is in the shared ConfigMap only" \
  '[cm("n8n").N8N_PROXY_HOPS, (pods[] as $p | cm($p) | has("N8N_PROXY_HOPS"))] == ["2", false, false, false]'
check no-ingress "N8N_WEBHOOK_URL and N8N_EDITOR_BASE_URL are still the module's, without an Ingress to derive them from" \
  'cm("n8n") | .N8N_WEBHOOK_URL == "https://n8n.test.example.com" and .N8N_EDITOR_BASE_URL == "https://n8n.test.example.com"'

scenario hops -var=n8n_proxy_hops=2
check hops "with an Ingress, n8n_proxy_hops = 2 replaces the chart's own 1 on main, webhook processor and worker" \
  '[cm("n8n-main").N8N_PROXY_HOPS, cm("n8n-webhook-processor").N8N_PROXY_HOPS, cm("n8n-worker").N8N_PROXY_HOPS, (cm("n8n") | has("N8N_PROXY_HOPS"))] == ["2", "2", "2", false]'

# ── Split webhook host ────────────────────────────────────────────────────────
# A webhook URL on another host changes N8N_WEBHOOK_URL alone: the editor URL,
# and with it the OAuth redirect URI, stays on the editor host. The module's
# Ingress settings reach the chart's webhook Ingress through ingress.webhook,
# the only keys it reads (className, annotations, tls).
scenario split -var=n8n_webhook_url=https://hooks.test.example.com -var=k8s_ingress_cluster_issuer=letsencrypt-prod
check split "N8N_WEBHOOK_URL moves to the webhook host while N8N_EDITOR_BASE_URL stays on the editor host" \
  'cm("n8n") | .N8N_WEBHOOK_URL == "https://hooks.test.example.com" and .N8N_EDITOR_BASE_URL == "https://n8n.test.example.com"'
check split "the webhook Ingress carries the module's ingress.webhook class, annotations (cert-manager issuer included) and TLS" \
  '[objs("Ingress")[] | select(.metadata.name == "n8n-webhook-processor") | [.spec.ingressClassName, .metadata.annotations, .spec.tls]]
   == [[$v[0].ingress.webhook.className, $v[0].ingress.webhook.annotations, $v[0].ingress.webhook.tls]]
   and ($v[0].ingress.webhook.annotations["cert-manager.io/cluster-issuer"] == "letsencrypt-prod")'
check split "the editor Ingress carries the module's class, annotations and TLS too" \
  '[objs("Ingress")[] | select(.metadata.name == "n8n-main") | [.spec.ingressClassName, .metadata.annotations, .spec.tls]]
   == [[$v[0].ingress.className, $v[0].ingress.annotations, $v[0].ingress.tls]]'

# ── Image tag ─────────────────────────────────────────────────────────────────
# An unset image.tag resolves to the chart's own appVersion (before chart
# 1.12.0 it rendered the floating `stable`), and the sidecar follows. n8n_image_tag
# defaults to this module's own pin, not null, so this scenario explicitly
# hands the choice back to the chart. A tfvars file, not -var: the CLI's -var
# flag parses "null" as the literal string "null" for a string-typed variable,
# not HCL null, so it never actually unsets the key the way a real caller's
# tfvars assignment would.
echo 'n8n_image_tag = null' >"$tmp/null-tag.tfvars"
scenario null-tag -var-file="$tmp/null-tag.tfvars"
check null-tag "n8n_image_tag = null omits image.tag from the values tree (so the check below is not vacuous)" \
  '$v[0] | has("image") and (.image | has("tag") | not)'
check null-tag "an unset tag resolves to the chart appVersion on n8n and on the runner sidecar" \
  '[pods[] as $p | ctr($p; $p).image] == ["docker.n8n.io/n8nio/n8n:" + $app, "docker.n8n.io/n8nio/n8n:" + $app, "docker.n8n.io/n8nio/n8n:" + $app]
   and (ctr("n8n-worker"; "task-runner").image == "n8nio/runners:" + $app)' \
  --arg app "$app_version"

# ── Extra CA bundle (n8n_extra_ca_pem) ────────────────────────────────────────
# The chart's extraVolumes/extraVolumeMounts/podAnnotations carry the module's
# ca-bundle Secret volume, its read-only mount at /etc/n8n-certs/ca-bundle.crt
# and the checksum/extra-ca pod annotation onto main, worker and webhook
# processor, and NODE_EXTRA_CA_CERTS rides the shared ConfigMap. The task
# runner sidecar is a separate container that loads neither the shared
# ConfigMap nor extraVolumeMounts, so it must not get any of it.
cat >"$tmp/ca-pem.tfvars" <<'EOT'
n8n_extra_ca_pem = <<-PEM
-----BEGIN CERTIFICATE-----
MIIBtest1234567890aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
-----END CERTIFICATE-----
PEM
EOT
scenario ca-pem -var-file="$tmp/ca-pem.tfvars"
check ca-pem "the module's ca-bundle volume, mount and checksum annotation reach the values tree (so the checks below are not vacuous)" \
  '$v[0] | .extraVolumes[0].name == "ca-bundle" and .extraVolumeMounts[0].mountPath == "/etc/n8n-certs/ca-bundle.crt" and (.podAnnotations["checksum/extra-ca"] | length > 0)'
check ca-pem "every n8n pod mounts the ca-bundle Secret volume" \
  '[pods[] as $p | [dep($p).spec.template.spec.volumes[] | select(.name == "ca-bundle") | .secret.secretName]] == [[$v[0].extraVolumes[0].secret.secretName], [$v[0].extraVolumes[0].secret.secretName], [$v[0].extraVolumes[0].secret.secretName]]'
check ca-pem "every n8n container mounts the bundle read-only at /etc/n8n-certs/ca-bundle.crt" \
  '[pods[] as $p | [ctr($p; $p).volumeMounts[]? | select(.name == "ca-bundle" and .mountPath == "/etc/n8n-certs/ca-bundle.crt" and .readOnly == true)] | length] == [1, 1, 1]'
check ca-pem "every n8n pod carries the checksum/extra-ca annotation, so a changed bundle rolls the pods" \
  '[pods[] as $p | dep($p).spec.template.metadata.annotations["checksum/extra-ca"] != null] == [true, true, true]'
check ca-pem "NODE_EXTRA_CA_CERTS is in the shared ConfigMap, which every n8n container loads" \
  'cm("n8n").NODE_EXTRA_CA_CERTS == "/etc/n8n-certs/ca-bundle.crt"
   and ([pods[] as $p | [ctr($p; $p).envFrom[]?.configMapRef.name | select(. == "n8n")] | length] == [1, 1, 1])'
check ca-pem "the task-runner sidecar gets no mount, no volume reference and no NODE_EXTRA_CA_CERTS" \
  '(ctr("n8n-worker"; "task-runner") | ([.volumeMounts[]? | select(.name == "ca-bundle")] | length == 0) and ([.envFrom[]?.configMapRef.name] == ["n8n-task-runner"]) and ([.env[]? | select(.name == "NODE_EXTRA_CA_CERTS")] | length == 0))
   and (cm("n8n-task-runner") | has("NODE_EXTRA_CA_CERTS") | not)'

# ── Postgres TLS CA ───────────────────────────────────────────────────────────
# Chart 2.0 renders database.ssl.ca into DB_POSTGRESDB_SSL_CA, and
# database.ssl.enabled into DB_POSTGRESDB_SSL_ENABLED, in the shared ConfigMap,
# and fails the render if an env map names either. So with a CA the module
# drops its own DB_POSTGRESDB_SSL_ENABLED and pins database.ssl.rejectUnauthorized
# true (the chart renders DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED only when it
# is false), leaving env.shared the only source of that name. Each of the
# three reaches every n8n container from exactly one place (the check below).
ca_pem=$(openssl req -x509 -newkey rsa:2048 -keyout /dev/null -nodes \
  -subj "/CN=n8n-pg-ca-test" -days 1 2>/dev/null)
cat >"$tmp/pg-ca.tfvars" <<EOF
db_postgresdb_ssl_reject_unauthorized = true
db_postgresdb_ssl_ca_pem = <<-CAEOT
${ca_pem}
CAEOT
EOF
scenario pg-ca -var-file="$tmp/pg-ca.tfvars"
check pg-ca "db_postgresdb_ssl_ca_pem reaches the values tree as database.ssl.{enabled,rejectUnauthorized,ca} (so the checks below are not vacuous)" \
  '$v[0].database.ssl | .enabled == true and .rejectUnauthorized == true and (.ca | length) > 0'
check pg-ca "the shared ConfigMap carries the CA, DB_POSTGRESDB_SSL_ENABLED = true and DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED = true" \
  'cm("n8n") | .DB_POSTGRESDB_SSL_CA == $v[0].database.ssl.ca and .DB_POSTGRESDB_SSL_ENABLED == "true" and .DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED == "true"'
check pg-ca "every n8n container gets each of the three from exactly one source" \
  '. as $all | all(pods[]; . as $p | ($all | ctr($p; $p) | env_names($all)) as $names | all("DB_POSTGRESDB_SSL_ENABLED", "DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED", "DB_POSTGRESDB_SSL_CA"; . as $n | [$names[] | select(. == $n)] | length == 1))'

# ── Node heap, credentials overwrite, DNS ─────────────────────────────────────
# Inputs that reach the chart through a path other inputs already exercise:
# this proves the chart accepts the specific shape the module emits.
scenario heap -var=n8n_node_max_old_space_size_mb=3072
check heap "NODE_OPTIONS = --max-old-space-size=3072 is in the shared ConfigMap" \
  'cm("n8n").NODE_OPTIONS == "--max-old-space-size=3072"'
check_none heap "NODE_OPTIONS reaches the n8n containers only: the task-runner ConfigMap has none" \
  '[cm("n8n-task-runner") | select(has("NODE_OPTIONS")) | "n8n-task-runner"]'

# n8n_credentials_overwrite_secret_ref: the module's Secret-backed volume,
# mount and CREDENTIALS_OVERWRITE_DATA_FILE entry all render together.
scenario credentials-overwrite -var='n8n_credentials_overwrite_secret_ref={"name":"n8n-credentials-overwrite"}'
check credentials-overwrite "every pod mounts the credentials-overwrite Secret volume, and every n8n container the one key, read-only" \
  '[pods[] as $p | [dep($p).spec.template.spec.volumes[] | select(.name == "credentials-overwrite") | .secret.secretName]] == [["n8n-credentials-overwrite"], ["n8n-credentials-overwrite"], ["n8n-credentials-overwrite"]]
   and ([pods[] as $p | [ctr($p; $p).volumeMounts[]? | select(.name == "credentials-overwrite") | [.mountPath, .readOnly]]] == [[["/etc/n8n/credentials-overwrite", true]], [["/etc/n8n/credentials-overwrite", true]], [["/etc/n8n/credentials-overwrite", true]]])'
check credentials-overwrite "CREDENTIALS_OVERWRITE_DATA_FILE in the shared ConfigMap points at the mounted file" \
  'cm("n8n").CREDENTIALS_OVERWRITE_DATA_FILE == "/etc/n8n/credentials-overwrite/credentials-overwrite.json"'

# n8n_dns_config: the chart's top-level dnsConfig accepts the shape the module
# emits and renders it into all three pod specs.
scenario dns -var='n8n_dns_config={"options":[{"name":"ndots","value":"1"}]}'
check dns "dnsConfig.options reaches the main, worker and webhook pod specs" \
  '[pods[] as $p | dep($p).spec.template.spec.dnsConfig.options] == [[{"name": "ndots", "value": "1"}], [{"name": "ndots", "value": "1"}], [{"name": "ndots", "value": "1"}]]'

# ── Execution limits ──────────────────────────────────────────────────────────
# Pruning: n8n_pruning_enabled = false is the only way to turn it off (the
# chart computes EXECUTIONS_DATA_PRUNE and refuses it in an env map), and
# setting the three cadence inputs replaces the chart's own defaults.
scenario pruning -var=n8n_pruning_enabled=false -var=n8n_pruning_hard_delete_buffer=2 -var=n8n_pruning_hard_delete_interval=30 -var=n8n_pruning_soft_delete_interval=120
check pruning "n8n_pruning_enabled = false sets EXECUTIONS_DATA_PRUNE=false and the three cadence inputs replace the chart's defaults, in the main and worker ConfigMaps" \
  '[cm("n8n-main"), cm("n8n-worker") | [.EXECUTIONS_DATA_PRUNE, .EXECUTIONS_DATA_HARD_DELETE_BUFFER, .EXECUTIONS_DATA_PRUNE_HARD_DELETE_INTERVAL, .EXECUTIONS_DATA_PRUNE_SOFT_DELETE_INTERVAL]] == [["false", "2", "30", "120"], ["false", "2", "30", "120"]]'

# n8n_execution_timeout = -1 is n8n's own "no limit": the chart emits no
# EXECUTIONS_TIMEOUT then, which is the one case where the reserved name is
# only a module guard (see the tag measurement below).
scenario no-timeout -var=n8n_execution_timeout=-1
check_none no-timeout "n8n_execution_timeout = -1 leaves EXECUTIONS_TIMEOUT out of every ConfigMap" \
  '[.[] | select(.kind == "ConfigMap") | select(.data | has("EXECUTIONS_TIMEOUT")) | .metadata.name]'

# Worker concurrency. n8n takes a worker's concurrency from
# N8N_CONCURRENCY_PRODUCTION_LIMIT when it is set and ignores the --concurrency
# flag, so the module sends the limit through env.worker (chart 2.0.0 removed
# executions.concurrency.productionLimit) and never both: the chart fails the
# render when a worker gets both.
scenario conc-limit -var=n8n_execution_concurrency_limit=50
check conc-limit "n8n_execution_concurrency_limit = 50 sets N8N_CONCURRENCY_PRODUCTION_LIMIT=50 in the worker ConfigMap only" \
  '[cm("n8n-worker").N8N_CONCURRENCY_PRODUCTION_LIMIT, (["n8n", "n8n-main", "n8n-webhook-processor", "n8n-task-runner"][] as $n | cm($n) | has("N8N_CONCURRENCY_PRODUCTION_LIMIT"))] == ["50", false, false, false, false]
   and (ctr("n8n-worker"; "n8n-worker").args == ["worker"])'
scenario conc-flag -var=n8n_worker_concurrency=7
check conc-flag "n8n_worker_concurrency = 7 renders --concurrency=7 on the worker and no N8N_CONCURRENCY_PRODUCTION_LIMIT" \
  'ctr("n8n-worker"; "n8n-worker").args == ["worker", "--concurrency=7"] and ([objs("ConfigMap")[] | select(.data | has("N8N_CONCURRENCY_PRODUCTION_LIMIT"))] | length == 0)'

# ── Task runners ──────────────────────────────────────────────────────────────
# n8n_task_runner_timeout reaches n8n (shared ConfigMap) and the runner (the
# sidecar's own ConfigMap), because each applies the limit; the launcher's idle
# shutdown reaches the sidecar only, and 0 ("never") must survive as "0".
scenario task-timeout -var=n8n_task_runner_timeout=900 -var=n8n_task_runner_auto_shutdown_timeout=0
check task-timeout "N8N_RUNNERS_TASK_TIMEOUT = 900 is in the shared and the task-runner ConfigMaps, and nowhere else" \
  '[(["n8n", "n8n-task-runner"][] as $n | cm($n).N8N_RUNNERS_TASK_TIMEOUT), (["n8n-main", "n8n-worker", "n8n-webhook-processor"][] as $n | cm($n) | has("N8N_RUNNERS_TASK_TIMEOUT"))] == ["900", "900", false, false, false]'
check task-timeout "n8n_task_runner_auto_shutdown_timeout = 0 reaches the sidecar as N8N_RUNNERS_AUTO_SHUTDOWN_TIMEOUT=0" \
  'cm("n8n-task-runner").N8N_RUNNERS_AUTO_SHUTDOWN_TIMEOUT == "0"'

# Python runs through the launcher config the module mounts (the n8nio/runners
# image decides, and chart 2.0 has no switch of its own), so turning it off
# changes a ConfigMap the module renders, not one byte of the chart's output.
scenario python-off -var=n8n_task_runner_python_enabled=false
if [[ ! -e "$tmp/python-off.rejected" && ! -e "$tmp/default.rejected" ]]; then
  if jq -e --slurpfile d "$tmp/default.json" '. == $d[0]' "$tmp/python-off.json" >/dev/null; then
    pass "python-off: n8n_task_runner_python_enabled = false changes nothing the chart renders (it acts on the launcher config only)"
  else
    fail "python-off: n8n_task_runner_python_enabled = false changed what the chart renders; the module's launcher-only switch no longer holds"
  fi
fi

scenario no-runners -var=n8n_task_runners_enabled=false
check_none no-runners "no task-runner sidecar, no sidecar ConfigMap and no runner token anywhere" \
  '[(objs("Deployment")[].spec.template.spec.containers[] | select(.name == "task-runner" or ([.env[]? | select(.name == "N8N_RUNNERS_AUTH_TOKEN")] | length > 0)) | .name),
    (objs("ConfigMap")[] | select(.metadata.name == "n8n-task-runner") | .metadata.name)]'

# ── Network policy ────────────────────────────────────────────────────────────
# Chart 2.0 renders networkPolicy.egress as given and, left empty, allows all
# egress, where chart 1.x always wrote the port allowlist. The module sends its
# own, so n8n_network_policy_enabled keeps its meaning; the ingress side stays
# the chart's default (the release's own pods, and any source, on the service
# port).
scenario network-policy -var=n8n_network_policy_enabled=true
check network-policy "the NetworkPolicy carries the module's egress port allowlist" \
  '[objs("NetworkPolicy")[] | .spec.egress] == [$v[0].networkPolicy.egress]
   and ($v[0].networkPolicy.egress | map(.ports[] | [.protocol, .port]) | sort) == [["TCP", 53], ["TCP", 443], ["TCP", 5432], ["TCP", 6379], ["UDP", 53]]'
check network-policy "the NetworkPolicy selects the release's pods and keeps the chart's default ingress rules" \
  '[objs("NetworkPolicy")[] | [.spec.policyTypes, (.spec.ingress | length), .spec.podSelector.matchLabels]] == [[["Ingress", "Egress"], 2, {"app.kubernetes.io/instance": "n8n", "app.kubernetes.io/name": "n8n"}]]'

# ── Redis TLS ─────────────────────────────────────────────────────────────────
# redis.tls replaces the QUEUE_BULL_REDIS_TLS env entry the module once sent:
# the chart computes the name from it and refuses it in an env map.
scenario redis-tls -var=redis_transit_encryption_enabled=true
check redis-tls "redis_transit_encryption_enabled sets QUEUE_BULL_REDIS_TLS=true in the shared ConfigMap, once" \
  'cm("n8n").QUEUE_BULL_REDIS_TLS == "true" and ([objs("ConfigMap")[] | select(.data | has("QUEUE_BULL_REDIS_TLS"))] | length == 1)'

# ── Filesystem binary data ────────────────────────────────────────────────────
# Chart 2.0 refuses N8N_DEFAULT_BINARY_DATA_MODE = filesystem as a literal in
# queue mode (it cannot tell that the pods share a disk), so the module sends
# a configMapKeyRef into the ConfigMap it creates, and the chart puts a
# reference in the container's own env list. The path rides the shared
# ConfigMap as a literal.
cat >"$tmp/fs.tfvars.json" <<'EOT'
{
  "n8n_binary_data_mode": "filesystem",
  "n8n_extra_volumes": [{"name": "shared-binary", "persistent_volume_claim": {"claim_name": "n8n-shared-rwx"}}],
  "n8n_extra_volume_mounts": [{"name": "shared-binary", "mount_path": "/opt/n8n-shared", "read_only": false}]
}
EOT
scenario fs-binary -var-file="$tmp/fs.tfvars.json"
check fs-binary "main, worker and webhook processor read N8N_DEFAULT_BINARY_DATA_MODE through a configMapKeyRef to the module's ConfigMap" \
  '[pods[] as $p | [ctr($p; $p).env[]? | select(.name == "N8N_DEFAULT_BINARY_DATA_MODE") | .valueFrom.configMapKeyRef]] == [[{"name": $cm, "key": "N8N_DEFAULT_BINARY_DATA_MODE"}], [{"name": $cm, "key": "N8N_DEFAULT_BINARY_DATA_MODE"}], [{"name": $cm, "key": "N8N_DEFAULT_BINARY_DATA_MODE"}]]' \
  --arg cm "$binary_cm"
check fs-binary "no ConfigMap carries the mode as a literal, and N8N_STORAGE_PATH is in the shared ConfigMap" \
  '([objs("ConfigMap")[] | select(.data | has("N8N_DEFAULT_BINARY_DATA_MODE"))] | length == 0) and (cm("n8n").N8N_STORAGE_PATH == "/opt/n8n-shared/storage")'
check fs-binary "the shared volume is mounted writable on every n8n container and on no sidecar" \
  '([pods[] as $p | [ctr($p; $p).volumeMounts[]? | select(.name == "shared-binary") | [.mountPath, .readOnly]]] == [[["/opt/n8n-shared", false]], [["/opt/n8n-shared", false]], [["/opt/n8n-shared", false]]])
   and ([ctr("n8n-worker"; "task-runner").volumeMounts[]? | select(.name == "shared-binary")] | length == 0)'

# ── Secret-backed variables ───────────────────────────────────────────────────
# A value written as a secretKeyRef (n8n_extra_env_from_secret,
# n8n_smtp.password_secret_ref, n8n_otel_exporter_otlp_headers_secret_ref)
# lands in each n8n container's own env list, so only that one key of the
# Secret is read. It must never reach a ConfigMap, which is not encrypted at
# rest, nor the sidecar.
cat >"$tmp/secrets.tfvars.json" <<'EOT'
{
  "n8n_extra_env_from_secret": [{"name": "MY_API_TOKEN", "secret_name": "caller-secret", "secret_key": "token"}],
  "n8n_smtp": {"host": "smtp.test.example.com", "sender": "n8n@test.example.com", "password_secret_ref": {"name": "caller-smtp"}},
  "n8n_otel_enabled": true,
  "n8n_otel_exporter_otlp_headers_secret_ref": {"name": "caller-otel"}
}
EOT
scenario secret-refs -var-file="$tmp/secrets.tfvars.json"
check secret-refs "each reference is in the env list of every n8n container as a secretKeyRef" \
  '[pods[] as $p | [ctr($p; $p).env[]? | select(.name == "MY_API_TOKEN" or .name == "N8N_SMTP_PASS" or .name == "N8N_OTEL_EXPORTER_OTLP_HEADERS") | [.name, .valueFrom.secretKeyRef.name, .valueFrom.secretKeyRef.key]] | sort]
   == ([1, 2, 3] | map([["MY_API_TOKEN", "caller-secret", "token"], ["N8N_OTEL_EXPORTER_OTLP_HEADERS", "caller-otel", "headers"], ["N8N_SMTP_PASS", "caller-smtp", "password"]]))'
check_none secret-refs "none of them is in a ConfigMap or on the task-runner sidecar" \
  '[(objs("ConfigMap")[] | select(.data | has("MY_API_TOKEN") or has("N8N_SMTP_PASS") or has("N8N_OTEL_EXPORTER_OTLP_HEADERS")) | .metadata.name),
    (ctr("n8n-worker"; "task-runner").env[]? | select(.name == "MY_API_TOKEN" or .name == "N8N_SMTP_PASS" or .name == "N8N_OTEL_EXPORTER_OTLP_HEADERS") | .name)]'

# ── Custom image and pull secrets ─────────────────────────────────────────────
# n8n_image_repository swaps the image on the three n8n containers (not the
# runner sidecar, which has its own image), and n8n_image_pull_secrets hands the
# ServiceAccount to the module: the chart renders none and the pods run as the
# module's n8n-pull account.
scenario custom-image -var=n8n_image_repository=registry.test.example.com/n8n -var=n8n_image_tag=3.4.1 -var='n8n_image_pull_secrets=["regcred"]'
check custom-image "the repository and tag reach the three n8n containers, and the sidecar keeps its own image" \
  '[pods[] as $p | ctr($p; $p).image] == ["registry.test.example.com/n8n:3.4.1", "registry.test.example.com/n8n:3.4.1", "registry.test.example.com/n8n:3.4.1"]
   and (ctr("n8n-worker"; "task-runner").image == "n8nio/runners:3.4.1")'
check custom-image "the chart renders no ServiceAccount and every pod runs as the module's n8n-pull account" \
  '(objs("ServiceAccount") | length == 0) and ([pods[] as $p | dep($p).spec.template.spec.serviceAccountName] == ["n8n-pull", "n8n-pull", "n8n-pull"])'

# ── Caller-managed Secrets ────────────────────────────────────────────────────
# The chart reads N8N_ENCRYPTION_KEY from the caller's Secret, the database
# password from the caller's Secret, and the Redis AUTH token from the caller's
# Secret, each by the name and key the module sends.
cat >"$tmp/caller-secrets.tfvars.json" <<'EOT'
{
  "n8n_encryption_key": null,
  "n8n_encryption_key_secret_ref": {"name": "caller-core"},
  "db_password": null,
  "db_password_secret_ref": {"name": "caller-db", "key": "pg-pass"},
  "redis_auth_token_secret_ref": {"name": "caller-redis", "key": "redis-pass"},
  "redis_username": "n8n-acl",
  "redis_port": 6380,
  "redis_key_prefix": "acme",
  "n8n_redis_timeout_threshold": 30000,
  "n8n_queue_worker_lock_duration": 120000,
  "n8n_queue_worker_lock_renew_time": 20000,
  "n8n_queue_worker_stalled_interval": 60000
}
EOT
scenario caller-secrets -var-file="$tmp/caller-secrets.tfvars.json"
check caller-secrets "N8N_ENCRYPTION_KEY, the database password and the Redis AUTH token are read from the caller's Secrets by the names and keys sent" \
  '[pods[] as $p | [ctr($p; $p).env[]? | select(.name == "N8N_ENCRYPTION_KEY" or .name == "DB_POSTGRESDB_PASSWORD" or .name == "QUEUE_BULL_REDIS_PASSWORD") | [.name, .valueFrom.secretKeyRef.name, .valueFrom.secretKeyRef.key]] | sort]
   == ([1, 2, 3] | map([["DB_POSTGRESDB_PASSWORD", "caller-db", "pg-pass"], ["N8N_ENCRYPTION_KEY", "caller-core", "N8N_ENCRYPTION_KEY"], ["QUEUE_BULL_REDIS_PASSWORD", "caller-redis", "redis-pass"]]))'
check caller-secrets "the Redis port, ACL user, key prefix, timeout threshold and the three worker lock settings are in the shared ConfigMap" \
  'cm("n8n") | [.QUEUE_BULL_REDIS_PORT, .QUEUE_BULL_REDIS_USERNAME, .N8N_REDIS_KEY_PREFIX, .QUEUE_BULL_PREFIX, .QUEUE_BULL_REDIS_TIMEOUT_THRESHOLD, .QUEUE_WORKER_LOCK_DURATION, .QUEUE_WORKER_LOCK_RENEW_TIME, .QUEUE_WORKER_STALLED_INTERVAL]
   == ["6380", "n8n-acl", "acme", "acme", "30000", "120000", "20000", "60000"]'

# ── Rolling main, sidecars ────────────────────────────────────────────────────
cat >"$tmp/sidecars.tfvars.json" <<'EOT'
{
  "n8n_main_strategy": "RollingUpdate",
  "n8n_extra_containers": [{"name": "log-shipper", "image": "registry.test.example.com/shipper:1", "ports": [{"container_port": 9000, "name": "metrics"}], "resources": {"cpu_request": "50m", "memory_limit": "64Mi"}}],
  "n8n_extra_init_containers": [{"name": "warm", "image": "busybox:1.36", "command": ["true"]}]
}
EOT
scenario sidecars -var-file="$tmp/sidecars.tfvars.json"
check sidecars "main rolls with maxSurge 0 and maxUnavailable 1" \
  'dep("n8n-main").spec.strategy == {"type": "RollingUpdate", "rollingUpdate": {"maxSurge": 0, "maxUnavailable": 1}}'
check sidecars "the extra container (resources flattened to requests and limits) and the init container reach all three pods" \
  '[pods[] as $p | dep($p).spec.template.spec | [[.containers[] | select(.name == "log-shipper") | [.ports[0].containerPort, .resources]], [.initContainers[]?.name]]]
   == ([1, 2, 3] | map([[[9000, {"requests": {"cpu": "50m"}, "limits": {"memory": "64Mi"}}]], ["warm"]]))'

# ── Reserved env names: the [chart] / [module] tags ───────────────────────────
# locals.tf n8n_managed_env_names tags every exact name with what else would
# catch a caller setting it in n8n_extra_env:
#   [chart]  the chart computes the name itself and fails the render when an
#            env map also sets it, so the module's plan-time guard only moves
#            that failure earlier and names the input to use;
#   [module] the chart accepts it, so the guard is the only protection.
# A tag is a claim about the chart, so it is measured here: the name is set
# in env.shared on top of the module's default values and `helm template`
# runs; a refusal that names the variable is [chart], a clean render is
# [module]. A refusal that does not name it would make the measurement
# meaningless and is reported as an error.

# $1: a values file, $2: an env name. Prints chart, module or error. Only the
# one name differs from values the chart accepts, so any refusal that
# mentions it is about it.
measure_reserved() {
  local out
  if out=$(helm template n8n "$chart_dir" -f "$1" --set-string "env.shared.$2=x" 2>&1 >/dev/null); then
    echo module
  elif [[ "$out" == *"$2"* ]]; then
    echo chart
  else
    echo error
  fi
}

# Two entries after the list are conditional and carry no tag of their own:
# NODE_OPTIONS (reserved while n8n_node_max_old_space_size_mb is set) and
# N8N_CONCURRENCY_PRODUCTION_LIMIT (while a clash is possible).
conditional_names="NODE_OPTIONS N8N_CONCURRENCY_PRODUCTION_LIMIT"
all_names=$(console -var=n8n_node_max_old_space_size_mb=3072 -var=n8n_execution_concurrency_limit=50 \
  <<<'jsonencode(local.n8n_managed_env_names)' | jq -r '. | fromjson | .[]')
tagged=$(sed -n -E '/^[[:space:]]*n8n_managed_env_names[[:space:]]*=[[:space:]]*concat\(\[/,/^[[:space:]]*\],?[[:space:]]*$/ s/^[[:space:]]*"([A-Z0-9_]+)",[[:space:]]*#[[:space:]]*\[(chart|module)\].*$/\1 \2/p' locals.tf)

if [[ -e "$tmp/default.rejected" ]]; then
  echo "SKIP: reserved names: the default scenario was refused above, so there are no accepted values to measure against" >&2
elif [[ -z "$tagged" ]]; then
  fail "reserved names: found no [chart]/[module] tag in locals.tf n8n_managed_env_names; the parser or the list changed shape"
else
  tag_failures=0
  while IFS= read -r name; do
    case " $conditional_names " in *" $name "*) continue ;; esac
    tag=$(awk -v n="$name" '$1 == n { print $2; exit }' <<<"$tagged")
    if [[ -z "$tag" ]]; then
      fail "reserved names: $name carries no [chart] or [module] tag in locals.tf"
      tag_failures=$((tag_failures + 1))
      continue
    fi
    measured=$(measure_reserved "$tmp/default.values.json" "$name")
    if [[ "$measured" != "$tag" ]]; then
      fail "reserved names: $name is tagged [$tag] in locals.tf, but chart $chart_version measures [$measured] on the module's default values"
      tag_failures=$((tag_failures + 1))
    fi
  done <<<"$all_names"
  if [[ "$tag_failures" -eq 0 ]]; then
    pass "reserved names: every tag in locals.tf n8n_managed_env_names matches what chart $chart_version does ($(wc -l <<<"$tagged" | tr -d ' ') names measured)"
  fi
fi

# What depends on the values rather than the chart alone. The first token of a
# tag is the answer on the module's defaults (an Ingress, a 7200 s execution
# timeout, no worker concurrency); these are the other answers the comment in
# locals.tf gives. $1 names the scenario whose values the name is measured on.
expect_measure() { # <scenario> <name> <chart|module> <why>
  local got
  [[ -e "$tmp/$1.rejected" ]] && return 0
  got=$(measure_reserved "$tmp/$1.values.json" "$2")
  if [[ "$got" == "$3" ]]; then
    pass "reserved names: $2 is [$3] $4"
  else
    fail "reserved names: $2 measures [$got] $4, but locals.tf says [$3]"
  fi
}
expect_measure no-ingress N8N_PROXY_HOPS module "without an Ingress or route (the chart computes it only with one)"
expect_measure no-timeout EXECUTIONS_TIMEOUT module "while n8n_execution_timeout = -1 (the chart skips it then)"
expect_measure default NODE_OPTIONS module "(the chart never computes it)"
expect_measure default N8N_CONCURRENCY_PRODUCTION_LIMIT module "while n8n_worker_concurrency is null"
expect_measure conc-flag N8N_CONCURRENCY_PRODUCTION_LIMIT chart "with n8n_worker_concurrency set (the chart refuses both reaching a worker)"

# ── Graceful shutdown ─────────────────────────────────────────────────────────
# n8n_termination_grace_period is the only source of
# N8N_GRACEFUL_SHUTDOWN_TIMEOUT (chart redis.worker.timeout, rendered once into
# the shared ConfigMap every pod family loads), and the pod's own grace period
# is that plus the preStop sleep, so the timeout always fits it. The name is
# reserved in n8n_extra_env because a second entry would duplicate the chart's.
scenario grace -var=n8n_termination_grace_period=120 -var=n8n_prestop_sleep=15
check grace "N8N_GRACEFUL_SHUTDOWN_TIMEOUT = 120 is in the shared ConfigMap and in no other ConfigMap" \
  '([objs("ConfigMap")[] | select(.data | has("N8N_GRACEFUL_SHUTDOWN_TIMEOUT")) | .metadata.name] == ["n8n"]) and cm("n8n").N8N_GRACEFUL_SHUTDOWN_TIMEOUT == "120"'
check grace "every pod's terminationGracePeriodSeconds is 135 (120 plus the 15 s preStop sleep)" \
  '[pods[] as $p | dep($p).spec.template.spec.terminationGracePeriodSeconds] == [135, 135, 135]'

# ── Deprecated names ──────────────────────────────────────────────────────────
# n8n_extra_env and n8n_extra_env_from_secret reject
# local.n8n_deprecated_env_names at plan time, which is only coherent while
# neither the module nor the chart renders any of them itself.
check_none default "none of local.n8n_deprecated_env_names is in a ConfigMap or an env list" \
  '[(objs("ConfigMap")[] | .metadata.name as $c | .data | keys[] | select(. as $k | $dep | any(. == $k)) | "\($c)/\(.)"),
    (objs("Deployment")[].spec.template.spec.containers[] | .name as $c | .env[]? | select(.name as $n | $dep | any(. == $n)) | "\($c)/\(.name)")]' \
  --argjson dep "$deprecated_names"

echo
if [[ "$FAIL" -ne 0 ]]; then
  echo "One or more chart-render checks failed against chart $chart_version. See FAIL lines above." >&2
  [[ "${KEEP_TMP:-}" == 1 ]] || echo "Re-run with KEEP_TMP=1 to keep the rendered scenarios for inspection." >&2
  exit 1
fi
echo "All chart-render checks passed against chart $chart_version."
