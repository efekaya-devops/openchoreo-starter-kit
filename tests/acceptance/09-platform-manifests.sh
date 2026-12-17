#!/bin/bash
# Platform manifests: `make platform` applies platform/base/ via
# server-side apply. Checks:
#   1. `make platform` exits 0 (run twice: idempotent, second run a no-op).
#   2. The default Project and default DeploymentPipeline exist.
#   3. All three Environments (development, staging, production) exist.
# See docs/learn/platform-manifests.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="platform manifests apply idempotently"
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

# 1. Apply twice; both runs must exit 0 (idempotency).
# Cluster mode: the Makefile pins the k3d kubeconfig, so apply the same manifests directly.
platform_apply() {
  if [ "$STARTER_KIT_MODE" = cluster ]; then
    platform_manifests | kubectl apply --server-side --force-conflicts --field-manager=starter-kit -f - >/dev/null
  else
    make platform
  fi
}
platform_apply
platform_apply
echo "ok: make platform exits 0 and is idempotent"

# 2. Default Project and DeploymentPipeline exist.
for obj in "project default" "deploymentpipeline default"; do
  # shellcheck disable=SC2086
  set -- $obj
  kind=$1; name=$2
  if ! kubectl get "$kind" "$name" -n default >/dev/null 2>&1; then
    echo "FAIL: $kind/$name not found in namespace default"
    exit 1
  fi
  echo "ok: $kind/$name exists"
done

# 3. All three Environments exist, and production is the production one.
for env in development staging production; do
  if ! kubectl get environment "$env" -n default >/dev/null 2>&1; then
    echo "FAIL: environment/$env not found"
    exit 1
  fi
  echo "ok: environment/$env exists"
done
is_prod=$(kubectl get environment production -n default \
  -o jsonpath='{.spec.isProduction}')
if [ "$is_prod" != "true" ]; then
  echo "FAIL: environment/production has isProduction=$is_prod, expected true"
  exit 1
fi
echo "ok: production is marked isProduction"