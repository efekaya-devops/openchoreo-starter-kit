#!/bin/bash
# Workload dependencies: the worker `caller` declares
# spec.dependencies.endpoints on `hello`; the platform injects the provider's
# in-cluster address as HELLO_URL. Checks:
#   1. hello-development and caller-development reach Ready.
#   2. HELLO_URL in the caller pod equals http://<serviceURL host>:<port> read
#      from hello-development's status.
#   3. A request from the caller pod to $HELLO_URL/greeter/greet answers
#      "Hello, Stranger!".
# Idempotent: kubectl apply only. See docs/learn/endpoint-dependencies.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="workload dependency injects HELLO_URL and caller reaches hello"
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
kubectl apply -f platform/samples/dependency/caller.yaml

kubectl wait releasebinding/hello-development releasebinding/caller-development \
  -n default --for=create --timeout=60s
kubectl wait releasebinding/hello-development releasebinding/caller-development \
  -n default --for=condition=Ready --timeout=180s
echo "ok: hello-development and caller-development Ready"

ns=$(kubectl get ns -l openchoreo.dev/namespace=default,openchoreo.dev/project=default,openchoreo.dev/environment=development \
  -o jsonpath='{.items[0].metadata.name}')
[ -n "$ns" ] || { echo "FAIL: no development data-plane namespace"; exit 1; }
pod=$(kubectl get pod -n "$ns" -l openchoreo.dev/component=caller \
  --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
[ -n "$pod" ] || { echo "FAIL: no Running caller pod in $ns"; exit 1; }

# Expected address from the provider's ReleaseBinding status.
sel='.status.endpoints[?(@.name=="http")].serviceURL'
host=$(kubectl get releasebinding hello-development -n default -o jsonpath="{$sel.host}")
port=$(kubectl get releasebinding hello-development -n default -o jsonpath="{$sel.port}")
[ -n "$host" ] && [ -n "$port" ] || { echo "FAIL: hello-development has no http serviceURL"; exit 1; }
want="http://$host:$port"

got=$(kubectl exec -n "$ns" "$pod" -- printenv HELLO_URL)
if [ "$got" != "$want" ]; then
  echo "FAIL: HELLO_URL='$got', expected '$want'"
  exit 1
fi
echo "ok: HELLO_URL=$got"

# A fresh pod IP needs ~20 s before kube-router admits traffic; then retry.
sleep 20
deadline=$((SECONDS + 60))
out=""
while [ "$SECONDS" -lt "$deadline" ]; do
  out=$(kubectl exec -n "$ns" "$pod" -- sh -c 'wget -q -T 5 -O- "$HELLO_URL/greeter/greet"' 2>/dev/null || true)
  [ "$out" = "Hello, Stranger!" ] && { echo "ok: caller reached hello: $out"; exit 0; }
  sleep 5
done
echo "FAIL: caller -> hello answered '${out:-}', expected 'Hello, Stranger!'"
exit 1
