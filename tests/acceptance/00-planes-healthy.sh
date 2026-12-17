#!/bin/bash
# Every pod in the cluster is Running or Completed. Pods that are still starting or
# terminating (probe pods of other tests, parallel builds) get up to 60 s to settle.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="all pods Running or Completed"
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
for _ in $(seq 12); do
  bad=$(kubectl get pods -A --no-headers | awk '$4 != "Running" && $4 != "Completed"')
  [ -z "$bad" ] && { echo "ok: all pods running"; exit 0; }
  sleep 5
done
echo "unhealthy pods:"; echo "$bad"; exit 1
