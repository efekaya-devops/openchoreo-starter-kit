#!/bin/bash
# Cells: each Project has its own data-plane namespace and the
# per-component NetworkPolicy admits only same-namespace traffic. Checks:
#   1. default -> hello 200 and other -> other-svc 200 (same project).
#   2. other -> hello and default -> other-svc are blocked (curl 000).
# Idempotent: kubectl apply only. Project "other" and other-svc stay running
# (the endpoint-visibility test reuses them). See docs/learn/cells.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="cells isolate ingress in both directions"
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

# wait_ready <kind/name> <timeout-seconds>
wait_ready() {
  local deadline=$((SECONDS + $2)) st=""
  while [ "$SECONDS" -lt "$deadline" ]; do
    st=$(kubectl get "$1" -n default \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    [ "$st" = "True" ] && return 0
    sleep 5
  done
  echo "FAIL: $1 not Ready within $2s (last status: '${st:-}')"
  kubectl get "$1" -n default -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' 2>/dev/null || true
  exit 1
}

ns_of() {
  kubectl get ns -l "openchoreo.dev/namespace=default,openchoreo.dev/project=$1,openchoreo.dev/environment=development" \
    -o jsonpath='{.items[0].metadata.name}'
}

ns_default="" ns_other=""
cleanup() {
  [ -n "$ns_default" ] && kubectl delete pod probe-cell -n "$ns_default" --ignore-not-found --now >/dev/null 2>&1
  [ -n "$ns_other" ] && kubectl delete pod probe-cell -n "$ns_other" --ignore-not-found --now >/dev/null 2>&1
  return 0
}

# 1. The providers: hello (project default) and other-svc (project other).
kubectl apply -f platform/samples/hello/component.yaml -f platform/samples/hello/workload.yaml
kubectl apply -f platform/projects/other.yaml
wait_ready projectreleasebinding/other-development 120
echo "ok: projectreleasebinding/other-development Ready"
kubectl apply -f platform/samples/cells/other-svc.yaml
wait_ready releasebinding/hello-development 180
wait_ready releasebinding/other-svc-development 180
echo "ok: hello and other-svc releasebindings Ready"

# 2. Namespaces by label, never by hash.
ns_default=$(ns_of default)
ns_other=$(ns_of other)
[ -n "$ns_default" ] && [ -n "$ns_other" ] && [ "$ns_default" != "$ns_other" ] \
  || { echo "FAIL: expected two distinct namespaces, got '$ns_default' '$ns_other'"; exit 1; }
echo "ok: default cell=$ns_default other cell=$ns_other"

# 3. One long-lived probe pod per cell; wait Ready, then 20 s for kube-router.
for ns in "$ns_default" "$ns_other"; do
  kubectl delete pod probe-cell -n "$ns" --ignore-not-found --now >/dev/null
  kubectl run probe-cell -n "$ns" --image=curlimages/curl:8.11.1 --restart=Never \
    --command -- sleep 300 >/dev/null
  kubectl wait -n "$ns" pod/probe-cell --for=condition=Ready --timeout=60s >/dev/null
done
sleep 20

# probe <from-ns> <host> -> prints the HTTP code (000 = no answer)
probe() {
  kubectl exec -n "$1" probe-cell -- curl -s -o /dev/null -w '%{http_code}' -m 5 \
    "http://$2:9090/greeter/greet" 2>/dev/null || true
}
hello="hello.$ns_default.svc.cluster.local"
osvc="other-svc.$ns_other.svc.cluster.local"

fail=0
check() { # <label> <expected> <got>
  if [ "$2" = "$3" ]; then echo "ok: $1 -> $3"; else echo "FAIL: $1 expected $2, got $3"; fail=1; fi
}
check "default -> hello (same cell)" 200 "$(probe "$ns_default" "$hello")"
check "other -> other-svc (same cell)" 200 "$(probe "$ns_other" "$osvc")"
check "other -> hello (cross cell)" 000 "$(probe "$ns_other" "$hello")"
check "default -> other-svc (cross cell)" 000 "$(probe "$ns_default" "$osvc")"
[ "$fail" = 0 ] || exit 1
