#!/bin/bash
# Sample Component reaches Ready: apply the hello Component + Workload, then
# poll the development ReleaseBinding (autoDeploy makes the platform create it)
# until its Ready condition is True. Idempotent: kubectl apply, re-runnable.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="sample Component hello-development becomes Ready"
acc_finish() {
  local rc="$1"
  if [ "$rc" -eq 0 ]; then
    [ "${ACC_CHILD:-0}" = "1" ] || echo "[PASS] $WHAT"
  else
    echo "[FAIL] $WHAT"
  fi
  exit "$rc"
}
trap 'rc=$?; cleanup 2>/dev/null || true; acc_finish "$rc"' EXIT

command -v kubectl >/dev/null || { echo "FAIL: kubectl required"; exit 1; }

kubectl apply -f platform/samples/hello/component.yaml
kubectl apply -f platform/samples/hello/workload.yaml

echo "waiting for releasebinding/hello-development to be Ready..."
deadline=$((SECONDS + 180))
while [ "$SECONDS" -lt "$deadline" ]; do
  ready=$(kubectl get releasebinding hello-development -n default \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  if [ "$ready" = "True" ]; then
    echo "ok: hello-development is Ready"
    exit 0
  fi
  sleep 5
done

echo "FAIL: hello-development not Ready within 180s (last condition status: '${ready:-}')"
kubectl get releasebinding hello-development -n default -o yaml 2>/dev/null | tail -20 || true
exit 1