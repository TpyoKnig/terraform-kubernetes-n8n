#!/usr/bin/env bash
# check-checkov.sh: run the checkov scan that gates CI.
#
# This is not a local imitation of the CI job: the `checkov` job in
# .github/workflows/terraform-tests.yml runs this exact script, so the flags,
# the config file and the exit code have a single definition. Findings are
# either fixed or annotated with an inline `checkov:skip=<ID>:<reason>` comment
# at the resource that causes them (see issue #27); .checkov.yaml carries no
# check suppressions, only the tests/ path exclusion. checkov exits non-zero on
# any finding that is neither fixed nor annotated, and that is what fails the
# build.
#
# Two passes: the configuration as written, then the module root alone with
# the opt-in toggles in tests/checkov/opt-in.tfvars turned on, because
# checkov's handling of a count-gated resource depends on the variable
# values it is given (details at pass 2 below).
#
# Usage:
#   tests/scripts/check-checkov.sh
#
# Requires checkov at the version CI pins (CHECKOV_VERSION in the workflow):
#   uv tool install checkov==<version>
#   # or: pipx install --force checkov==<version>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
WORKFLOW="$REPO_ROOT/.github/workflows/terraform-tests.yml"

if ! command -v checkov >/dev/null 2>&1; then
  echo "checkov not found on PATH. Install it: uv tool install checkov" >&2
  exit 1
fi

# checkov results depend on the checkov version, not only on the code being
# scanned: 3.3.9 evaluates whole check families against resources reached
# through a local module source (this module, as called by examples/*) that
# 3.3.0 skipped without reporting anything at all. So a clean run on an
# arbitrary version says nothing about whether the gate passes. The pin lives in
# the workflow, making that file the single source of truth for CI and for here;
# CHECKOV_VERSION_CHECK=off bypasses this, which is what you want when trying a
# newer release before pinning it.
PINNED="$(sed -n 's/^[[:space:]]*CHECKOV_VERSION:[[:space:]]*"\([^"]*\)".*/\1/p' "$WORKFLOW" | head -1)"
INSTALLED="$(checkov --version 2>/dev/null | tr -d '[:space:]')"

if [[ "${CHECKOV_VERSION_CHECK:-on}" != "off" && -n "$PINNED" && "$INSTALLED" != "$PINNED" ]]; then
  cat >&2 <<EOF
checkov version mismatch: installed $INSTALLED, CI pins $PINNED.

Results are not comparable across versions, so this run would not tell you
whether CI passes. Install the pinned version:

  uv tool install checkov==$PINNED
  # or: pipx install --force checkov==$PINNED

The pin lives in $WORKFLOW (CHECKOV_VERSION).
Set CHECKOV_VERSION_CHECK=off to run anyway.
EOF
  exit 1
fi

cd "$REPO_ROOT"
# Any exported TF_VAR_* makes checkov ignore --var-file (measured upstream on
# 3.3.20: a single unrelated TF_VAR_location left pass 2 at pass 1's counts,
# with the opt-in resources never reached), so the scan must not inherit them.
# Removed with `env -u` rather than `unset`: names that are not shell
# identifiers, such as TF_VAR_bad-name, still reach child processes, and
# bash either omits them from `compgen -e` or fails to `unset` them. `env -0`
# keeps a value containing a newline from posing as another entry.
ENV_UNSET=()
while IFS= read -r -d '' entry; do
  name="${entry%%=*}"
  if [[ "$name" == TF_VAR_* ]]; then
    ENV_UNSET+=(-u "$name")
  fi
done < <(env -0)

# The ${arr[@]+...} form keeps an empty array from tripping `set -u` on
# bash 3.2, the macOS /bin/bash.
SCAN=(env ${ENV_UNSET[@]+"${ENV_UNSET[@]}"} checkov -d . --framework terraform --config-file .checkov.yaml --compact)

# Pass 1: the module and every example exactly as written. --quiet prints
# failures only, so a clean pass is silent apart from the summary line.
echo "checkov pass 1/2: defaults"
"${SCAN[@]}" --quiet

# Pass 2: the module root alone, with every opt-in toggle in
# tests/checkov/opt-in.tfvars turned on. checkov evaluates `count` from
# variable defaults, so a resource that is off in the module defaults is only
# evaluated as a single unresolved instance at best (pass 1 reports
# `kubernetes_service_v1.n8n_main_metrics_lan` without an index), and only
# with its toggle on does checkov resolve the count and report
# `...n8n_main_metrics_lan[0]`, which is the address pass 2 asserts below.
# examples/ is excluded here on purpose: every example calls this module as
# `module.n8n`, and measured on 3.4.7 a scan that includes them reports the
# module's resources only through those calls, with the example's own
# arguments, so --var-file never reaches the module root's variables.
# tests/checkov/opt-in.tfvars lists the toggles; OPT_IN_RESOURCES lists the
# addresses the pass must reach, so a rename or a toggle that stops resolving
# fails here instead of silently shrinking coverage. Add to both when adding
# an opt-in Kubernetes resource that checkov has a check for.
OPT_IN_TFVARS="tests/checkov/opt-in.tfvars"
OPT_IN_RESOURCES=(
  "kubernetes_service_v1.n8n_main_metrics_lan[0]"
  "kubernetes_service_v1.cnpg_lan[0]"
  "kubernetes_secret.n8n_ca_bundle"
)

echo "checkov pass 2/2: opt-in resources, module root only (--var-file $OPT_IN_TFVARS)"
# Not --quiet: PASSED lines are what prove the scan reached each resource.
# The full listing is kept in a temp file and only the summary is echoed.
OPT_IN_REPORT="$(mktemp)"
trap 'rm -f "$OPT_IN_REPORT"' EXIT
set +e
"${SCAN[@]}" --skip-path examples --skip-path tests --var-file "$OPT_IN_TFVARS" > "$OPT_IN_REPORT"
rc=$?
set -e

# On findings, show only the failed blocks, the way --quiet would have. A
# block is one "Check:" line and its indented detail lines.
if [[ $rc -ne 0 ]]; then
  awk '
    /^Check:/ { if (block ~ /FAILED for resource/) printf "%s", block; block = $0 "\n"; next }
    /^[[:space:]]/ { block = block $0 "\n"; next }
    { if (block ~ /FAILED for resource/) printf "%s", block; block = "" }
    END { if (block ~ /FAILED for resource/) printf "%s", block }
  ' "$OPT_IN_REPORT"
fi
grep -E "^(Passed checks|terraform scan results)" "$OPT_IN_REPORT" || true

for address in "${OPT_IN_RESOURCES[@]}"; do
  if ! awk -v address="$address" 'index($0, "for resource: ") { sub(/^.*for resource: /, ""); if ($0 == address) found = 1 } END { exit !found }' "$OPT_IN_REPORT"; then
    echo "checkov pass 2 did not reach $address: no check was evaluated against it." >&2
    echo "Either its toggle is missing from $OPT_IN_TFVARS or the resource was renamed." >&2
    exit 1
  fi
done

# Evidence that the opt-in resources really were evaluated, not just present.
grep -F "for resource: " "$OPT_IN_REPORT" | awk -F'for resource: ' '{print "  reached: " $2}' | sort -u

exit "$rc"
