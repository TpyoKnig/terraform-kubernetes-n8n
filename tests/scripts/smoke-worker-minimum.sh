#!/usr/bin/env bash
# Return success when either KEDA mechanism intentionally holds workers at zero.
smoke_worker_scaled_to_zero() {
  local namespace="$1" min_replicas paused_replicas
  min_replicas=$(kubectl get scaledobject n8n-worker -n "$namespace" \
    -o jsonpath='{.spec.minReplicaCount}' 2>/dev/null || true)
  paused_replicas=$(kubectl get scaledobject n8n-worker -n "$namespace" \
    -o jsonpath='{.metadata.annotations.autoscaling\.keda\.sh/paused-replicas}' 2>/dev/null || true)
  [[ "$min_replicas" == "0" || "$paused_replicas" == "0" ]]
}
