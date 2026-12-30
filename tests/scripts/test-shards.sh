#!/usr/bin/env bash
# Copyright (c) 2026 TpyoKnig
# SPDX-License-Identifier: MIT

# The one map from CI shard to root test files.
#
# The root suite took 35-60 minutes in one job, so CI runs it as several
# parallel jobs (test, test-floor and test-opentofu each carry a `shard:`
# matrix entry per name below) and every job runs only its shard's files with
# `-filter`. `task test` ignores the map and runs every file.
#
# Usage:
#   tests/scripts/test-shards.sh list           shard names, one per line
#   tests/scripts/test-shards.sh filters NAME   the -filter flags for one shard
#   tests/scripts/test-shards.sh gaps NAME      exit 0 if NAME also runs tests/opentofu-gaps
#   tests/scripts/test-shards.sh check          every tests/*.tftest.hcl is in exactly one
#                                               shard, and the workflow runs every shard
#                                               in each of its three root test jobs
#
# Adding a tests/*.tftest.hcl: add it to a shard below, or `check` fails.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

WORKFLOW=".github/workflows/terraform-tests.yml"
# "shard-name file file ...", one shard per line. The first shard also runs
# tests/opentofu-gaps, so the gaps run once per job kind rather than per shard.
SHARDS=(
  "workload tests/workload.tftest.hcl"
  "data-and-scaling tests/data-and-scaling.tftest.hcl"
  "pods-and-pooler tests/pods-and-pooler.tftest.hcl"
  "chart-and-env tests/chart-and-env.tftest.hcl tests/infrastructure-only.tftest.hcl"
)

files_of() {
  local entry
  for entry in "${SHARDS[@]}"; do
    [[ "${entry%% *}" == "$1" ]] && { echo "${entry#* }"; return 0; }
  done
  echo "unknown shard: $1" >&2
  return 1
}

case "${1:-}" in
  list)
    for entry in "${SHARDS[@]}"; do echo "${entry%% *}"; done
    ;;
  filters)
    files="$(files_of "${2:?shard name}")"
    for f in $files; do printf -- '-filter=%s ' "$f"; done
    echo
    ;;
  gaps)
    [[ "${2:?shard name}" == "${SHARDS[0]%% *}" ]]
    ;;
  check)
    failures=0
    for f in tests/*.tftest.hcl; do
      n=0
      for entry in "${SHARDS[@]}"; do
        for g in ${entry#* }; do [[ "$g" == "$f" ]] && n=$((n + 1)); done
      done
      if [[ "$n" -ne 1 ]]; then
        echo "$f is in $n shards, expected exactly 1: add it to SHARDS in $0" >&2
        failures=$((failures + 1))
      fi
    done
    for entry in "${SHARDS[@]}"; do
      for g in ${entry#* }; do
        [[ -f "$g" ]] || { echo "$g is listed in a shard but does not exist" >&2; failures=$((failures + 1)); }
      done
      for job in test test-floor test-opentofu; do
        n="$(awk -v job="$job" '$0 == "  " job ":" { in_job = 1; next } in_job && /^  [[:alnum:]_-]+:/ { exit } in_job { print }' "$WORKFLOW" | grep -c -E "shard: ${entry%% *}([ ,}]|$)" || true)"
        if [[ "$n" -ne 1 ]]; then
          echo "$WORKFLOW job $job lists shard ${entry%% *} $n time(s), expected 1" >&2
          failures=$((failures + 1))
        fi
      done
    done
    known="|"
    for entry in "${SHARDS[@]}"; do known="$known${entry%% *}|"; done
    while read -r name; do
      [[ "$known" == *"|$name|"* ]] || { echo "$WORKFLOW names shard $name, which is not in SHARDS" >&2; failures=$((failures + 1)); }
    done < <(sed -n 's/.*shard: \([a-z-]*\).*/\1/p' "$WORKFLOW" | sort -u)
    [[ "$failures" -eq 0 ]] || exit 1
    echo "test shards OK: ${#SHARDS[@]} shards cover every tests/*.tftest.hcl"
    ;;
  *)
    sed -n '/^# Usage:/,/^$/p' "$0" >&2
    exit 2
    ;;
esac
