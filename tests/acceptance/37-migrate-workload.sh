#!/bin/bash
# scripts/migrate-workload.sh moves migdemo from default to migdemo-target on
# development; the source is gone and the target answers. See docs/learn/migration.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
WHAT="migrate-workload.sh moves migdemo to migdemo-target"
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
cleanup() {
  for ns in default migdemo-target; do
    kubectl delete component migdemo -n "$ns" --ignore-not-found --wait=true --timeout=120s
    kubectl delete workload migdemo-workload -n "$ns" --ignore-not-found
    kubectl delete secretreference migdemo-secret -n "$ns" --ignore-not-found
  done
  kubectl exec -n openbao openbao-0 -- sh -c "BAO_TOKEN=root bao kv metadata delete secret/migdemo-secret" >/dev/null
  scripts/new-namespace.sh migdemo-target --delete
}

command -v kubectl >/dev/null || { echo "FAIL: kubectl required"; exit 1; }

img=ghcr.io/openchoreo/samples/greeter-service:latest
scripts/new-namespace.sh migdemo-target
# migdemo reads MIGDEMO_TOKEN; the key must exist before the pod starts.
kubectl exec -n openbao openbao-0 -- sh -c "BAO_TOKEN=root bao kv put secret/migdemo-secret value='tok-$RANDOM'" >/dev/null
kubectl apply -f platform/samples/migration/secretreference.yaml
kubectl apply -f platform/samples/migration/migdemo.yaml
kubectl wait releasebinding/migdemo-development -n default --for=create --timeout=60s
kubectl wait releasebinding/migdemo-development -n default --for=condition=Ready --timeout=180s

start=$SECONDS
scripts/migrate-workload.sh migdemo default migdemo-target --cutover
echo "migration took $((SECONDS - start))s"

# k3s kube-router refuses a new pod's traffic for a few seconds.
url="$(app_url development migdemo-target)/migdemo-http/greeter/greet"
code=000
for _ in $(seq 20); do
  code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$url" || true)
  [ "$code" = 200 ] && break
  sleep 3
done
[ "$code" = 200 ] || { echo "FAIL: $url returned $code"; exit 1; }
echo "ok: $url answers 200"

! kubectl get component migdemo -n default >/dev/null 2>&1 || { echo "FAIL: migdemo still in default"; exit 1; }
echo "ok: migdemo gone from default"

got=$(kubectl get workload migdemo-workload -n migdemo-target -o jsonpath='{.spec.container.image}')
[ "$got" = "$img" ] || { echo "FAIL: image is '$got', want '$img'"; exit 1; }
echo "ok: image unchanged"
