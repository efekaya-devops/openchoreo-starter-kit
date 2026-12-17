#!/bin/bash
# Pod Security Admission on app namespaces: the cell namespaces carry the
# labels and a privileged pod is refused. See docs/learn/security-baseline.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

WHAT="app namespaces enforce Pod Security baseline"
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
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"

probe="psa-probe-$$"
probe_ns=""
cleanup() {
  [ -z "$probe_ns" ] || kubectl delete pod "$probe" -n "$probe_ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

want() { # <label key> <value> <ns> <kubectl args...>
  local key=$1 value=$2 ns=$3 got
  shift 3
  got=$(kubectl "$@" get ns "$ns" -o jsonpath="{.metadata.labels.pod-security\.kubernetes\.io/$key}")
  [ "$got" = "$value" ] || { echo "FAIL: $ns label $key is '$got', want $value"; exit 1; }
}

img=ghcr.io/openchoreo/samples/greeter-service:latest
for project in default other; do
  ns=$(kubectl get ns -o name \
    -l "openchoreo.dev/namespace=default,openchoreo.dev/project=$project,openchoreo.dev/environment=development" \
    | sed 's#namespace/##')
  [ "$(echo "$ns" | grep -c .)" = 1 ] || { echo "FAIL: want one development namespace for project $project, got '$ns'"; exit 1; }
  want enforce baseline "$ns"
  want warn restricted "$ns"
  want audit restricted "$ns"
  echo "ok: $ns carries enforce=baseline warn/audit=restricted"

  probe_ns=$ns
  if out=$(kubectl run "$probe" -n "$ns" --image="$img" \
    --overrides="{\"spec\":{\"containers\":[{\"name\":\"p\",\"image\":\"$img\",\"securityContext\":{\"privileged\":true}}]}}" 2>&1); then
    echo "FAIL: privileged pod was admitted in $ns"; exit 1
  fi
  echo "$out" | grep -q 'violates PodSecurity' || { echo "FAIL: rejection in $ns lacks 'violates PodSecurity':"; echo "$out"; exit 1; }
  cleanup
  echo "ok: privileged pod refused in $ns"
done

# Production lives on the second cluster; read-only label check, skipped if absent.
prod=$HOME/.kube/k3d-openchoreo-prod.yaml
if [ "$STARTER_KIT_MODE" = local ] && [ -f "$prod" ]; then
  ns=$(kubectl --kubeconfig "$prod" get ns -o name \
    -l "openchoreo.dev/namespace=default,openchoreo.dev/project=default,openchoreo.dev/environment=production" | sed 's#namespace/##')
  [ -n "$ns" ] || { echo "FAIL: no production namespace on the prod cluster"; exit 1; }
  want enforce baseline "$ns" --kubeconfig "$prod"
  echo "ok: $ns (prod cluster) carries enforce=baseline"
fi
