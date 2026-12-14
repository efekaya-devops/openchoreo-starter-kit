#!/bin/bash
# Second data plane `prod` (cluster openchoreo-prod) is registered and connected, its
# pods are healthy, and the VM still has memory left. Skips when no prod cluster exists.
# See docs/learn/multi-cluster.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
WHAT="second data plane prod connected, pods healthy, memory ok"
acc_finish() {
  local rc="$1"
  if [ "$rc" -eq 0 ]; then
    [ "${ACC_CHILD:-0}" = "1" ] || echo "[PASS] $WHAT"
  else
    echo "[FAIL] $WHAT"
  fi
  exit "$rc"
}
trap 'rc=$?; acc_finish "$rc"' EXIT

if ! k3d cluster list openchoreo-prod >/dev/null 2>&1; then
  WHAT="second data plane (skipped: no prod cluster)"
  echo "skip: no prod cluster (see docs/learn/multi-cluster.md)"
  exit 0
fi

PROD=(kubectl --kubeconfig "$HOME/.kube/k3d-openchoreo-prod.yaml" --context k3d-openchoreo-prod)

# a. The first cluster sees agent prod connected.
conn=$(kubectl get clusterdataplane prod -o jsonpath='{.status.agentConnection.connected}')
[ "$conn" = "true" ] || { echo "FAIL: clusterdataplane/prod connected='$conn'"; exit 1; }
echo "ok: clusterdataplane/prod connected"

# b. Every pod on the prod cluster is Running or Completed (same rule as test 00).
for _ in $(seq 12); do
  bad=$("${PROD[@]}" get pods -A --no-headers | awk '$4 != "Running" && $4 != "Completed"')
  [ -z "$bad" ] && break
  sleep 5
done
[ -z "$bad" ] || { echo "FAIL: unhealthy pods on prod:"; echo "$bad"; exit 1; }
echo "ok: all prod pods running"

# c. Memory headroom with both clusters up.
bash scripts/check-memory.sh after >/dev/null || { echo "FAIL: check-memory.sh after is NO-GO"; exit 1; }
echo "ok: memory after is GO"
