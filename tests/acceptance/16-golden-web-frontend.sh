#!/bin/bash
# Golden path web-frontend: readiness probe only, no HPA, an external route.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="golden path web-frontend renders our defaults"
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
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"

C=gp-web
cleanup() {
  kubectl delete component "$C" -n default --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  kubectl delete workload "$C-workload" -n default --ignore-not-found >/dev/null 2>&1 || true
}

kubectl apply -f platform/golden-paths/
kubectl apply -f platform/samples/golden-web/app.yaml

deadline=$((SECONDS + 180)); ready=""
while [ "$SECONDS" -lt "$deadline" ]; do
  ready=$(kubectl get releasebinding "$C-development" -n default \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  sleep 5
done
if [ "$ready" != "True" ]; then
  echo "FAIL: $C-development not Ready within 180s"
  kubectl get component "$C" -n default -o jsonpath='{.status.conditions}' || true
  exit 1
fi

dep=$(kubectl get deploy -A -l "openchoreo.dev/component=$C,openchoreo.dev/environment=development" -o json)
echo "$dep" | jq -e '.items | length == 1' >/dev/null || { echo "FAIL: expected exactly one Deployment"; exit 1; }
echo "$dep" | jq -e '.items[0].spec.template.spec.containers[0]
  | .resources.limits.cpu == "200m" and .resources.limits.memory == "256Mi"
    and .resources.requests.cpu == "50m" and .resources.requests.memory == "64Mi"' >/dev/null \
  || { echo "FAIL: limits/requests are not the web-frontend defaults"; exit 1; }
echo "$dep" | jq -e '.items[0].spec.template.spec.containers[0]
  | .readinessProbe.httpGet.path == "/greeter/greet" and .readinessProbe.httpGet.port == 9090' >/dev/null \
  || { echo "FAIL: readiness probe missing or wrong"; exit 1; }
echo "$dep" | jq -e '.items[0].spec.template.spec.containers[0].livenessProbe == null' >/dev/null \
  || { echo "FAIL: web-frontend must not have a liveness probe"; exit 1; }
kubectl get hpa -A -l "openchoreo.dev/component=$C" -o json | jq -e '.items | length == 0' >/dev/null \
  || { echo "FAIL: web-frontend must not have an HPA"; exit 1; }
kubectl get httproute -A -l "openchoreo.dev/component=$C,openchoreo.dev/endpoint-visibility=external" -o json \
  | jq -e '.items | length >= 1' >/dev/null || { echo "FAIL: no external HTTPRoute"; exit 1; }
echo "ok: web-frontend golden path renders limits, readiness only, no HPA, external route"
