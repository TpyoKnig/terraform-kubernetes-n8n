#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/smoke-worker-minimum.sh"

MIN_REPLICAS=
PAUSED_REPLICAS=
TEST_NAMESPACE=smoke-test
kubectl() {
  [[ $# -eq 7 && "$1" == get && "$2" == scaledobject && "$3" == n8n-worker && "$4" == -n && "$5" == "$TEST_NAMESPACE" && "$6" == -o ]] || {
    echo "unexpected kubectl call: $*" >&2
    return 2
  }
  case "$7" in
    'jsonpath={.spec.minReplicaCount}') printf '%s' "$MIN_REPLICAS" ;;
    'jsonpath={.metadata.annotations.autoscaling\.keda\.sh/paused-replicas}') printf '%s' "$PAUSED_REPLICAS" ;;
    *) echo "unexpected kubectl path: $7" >&2; return 2 ;;
  esac
}

expect() {
  local label="$1" want_zero="$2" actual_zero=false
  MIN_REPLICAS="$3"
  PAUSED_REPLICAS="$4"
  if smoke_worker_scaled_to_zero "$TEST_NAMESPACE"; then actual_zero=true; fi
  if [[ "$actual_zero" != "$want_zero" ]]; then
    echo "FAIL: $label (min=$MIN_REPLICAS paused=$PAUSED_REPLICAS, got $actual_zero)" >&2
    exit 1
  fi
  echo "PASS: $label"
}

expect 'KEDA floor zero' true 0 ''
expect 'paused replicas zero' true 1 0
expect 'paused replicas above zero' false 1 2
expect 'ordinary worker floor' false 1 ''
