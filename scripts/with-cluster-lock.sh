#!/bin/bash
# Runs a command while holding a cluster-wide lock (ConfigMap acceptance-lock in namespace default),
# so parallel runs never run the acceptance suite at the same time
# (test 22 rewrites one OpenBao key; probe pods trip test 00). A lock older than 20 min is stale.
set -uo pipefail
[ -n "${ACCEPTANCE_LOCK_HELD:-}" ] && exec "$@"  # nested call: the caller holds it
L=acceptance-lock
until kubectl create configmap "$L" -n default --from-literal=holder="$(hostname):$$" >/dev/null 2>&1; do
  ts=$(kubectl get configmap "$L" -n default -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
  if [ -n "$ts" ] && [ $(( $(date +%s) - $(TZ=UTC date -j -f %Y-%m-%dT%H:%M:%SZ "$ts" +%s 2>/dev/null || date -d "$ts" +%s) )) -gt 1200 ]; then
    echo "removing stale $L from $ts"; kubectl delete configmap "$L" -n default --ignore-not-found >/dev/null
  else
    echo "waiting for $L (held since $ts)"; sleep 10
  fi
done
trap 'kubectl delete configmap "$L" -n default --ignore-not-found >/dev/null' EXIT
ACCEPTANCE_LOCK_HELD=1 "$@"
