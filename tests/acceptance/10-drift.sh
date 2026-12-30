#!/bin/bash
# Drift gate: the running cluster must match platform/base/
# exactly. `kubectl diff` compares what the manifests would produce (a
# server-side dry-run apply) against the live objects. Exit codes:
#   0 = no drift, 1 = drift, >1 = error. Any non-zero outcome fails.
# See docs/learn/kubectl-diff.md.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.." || exit 1

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="no drift between cluster and platform/base"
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

# Scope: platform/base/ only. Samples under platform/samples/ change by
# themselves (status, releases) and would make the gate flaky.
# The apply flags mirror `make platform` so field-ownership conflicts
# surface as a diff instead of an Error from server (Conflict).
# KUBECONFIG defaults to the k3d kubeconfig when run outside make.
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"

output=$(platform_manifests | kubectl diff --server-side --force-conflicts \
  --field-manager=starter-kit \
  -f - 2>&1)
rc=$?

if [ "$rc" -eq 0 ]; then
  echo "ok: no drift — cluster matches platform/base/"
elif [ "$rc" -eq 1 ]; then
  echo "FAIL: drift between cluster and platform/base/:"
  echo "$output"
  exit 1
else
  echo "FAIL: kubectl diff errored (exit $rc):"
  echo "$output"
  exit 1
fi