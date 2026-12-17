#!/bin/bash
# Endpoint visibility: what the Workload endpoint `visibility`
# list does. hello is `external`, vis-project is `project`, vis-namespace is
# `namespace`. Checks:
#   1. gateway: hello 200; vis-project and vis-namespace 404 (no HTTPRoute).
#   2. pod in project default: all three answer "Hello, Stranger!".
#   3. pod in project other: hello and vis-project BLOCKED, vis-namespace answers.
# Idempotent: kubectl apply only. Needs project "other".
# See docs/learn/endpoints.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="endpoint visibility matrix holds"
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
command -v curl >/dev/null || { echo "FAIL: curl required"; exit 1; }

ns_default="" ns_other=""
cleanup() {
  [ -n "$ns_default" ] && kubectl delete pod probe-vis -n "$ns_default" --ignore-not-found --now >/dev/null 2>&1
  [ -n "$ns_other" ] && kubectl delete pod probe-vis -n "$ns_other" --ignore-not-found --now >/dev/null 2>&1
  return 0
}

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

# 1. Providers. Project and binding first, Components of "other" are not needed.
kubectl apply -f platform/samples/hello/component.yaml -f platform/samples/hello/workload.yaml
kubectl apply -f platform/projects/other.yaml
wait_ready projectreleasebinding/other-development 120
kubectl apply -f platform/samples/visibility/vis-project.yaml -f platform/samples/visibility/vis-namespace.yaml
for c in hello vis-project vis-namespace; do wait_ready "releasebinding/$c-development" 180; done
echo "ok: hello, vis-project, vis-namespace releasebindings Ready"

fail=0
check() { # <label> <expected> <got>
  if [ "$2" = "$3" ]; then echo "ok: $1 -> $3"; else echo "FAIL: $1 expected $2, got $3"; fail=1; fi
}

# 2. Gateway: only external endpoints get an HTTPRoute.
gw=$(app_url development default)
code() { curl -s -o /dev/null -w '%{http_code}' -m 10 "$gw/$1-http/greeter/greet" || true; }
check "gateway hello (external)" 200 "$(code hello)"
check "gateway vis-project (project)" 404 "$(code vis-project)"
check "gateway vis-namespace (namespace)" 404 "$(code vis-namespace)"

# 3. Namespaces by label, in-cluster hosts from the ReleaseBinding status.
ns_of() {
  kubectl get ns -l "openchoreo.dev/namespace=default,openchoreo.dev/project=$1,openchoreo.dev/environment=development" \
    -o jsonpath='{.items[0].metadata.name}'
}
host_of() {
  kubectl get "releasebinding/$1-development" -n default \
    -o jsonpath='{.status.endpoints[?(@.name=="http")].serviceURL.host}'
}
ns_default=$(ns_of default)
ns_other=$(ns_of other)
[ -n "$ns_default" ] && [ -n "$ns_other" ] && [ "$ns_default" != "$ns_other" ] \
  || { echo "FAIL: expected two distinct namespaces, got '$ns_default' '$ns_other'"; exit 1; }
h_ext=$(host_of hello); h_proj=$(host_of vis-project); h_ns=$(host_of vis-namespace)
[ -n "$h_ext" ] && [ -n "$h_proj" ] && [ -n "$h_ns" ] || { echo "FAIL: missing serviceURL.host in releasebinding status"; exit 1; }

# 4. One long-lived probe pod per project; wait Ready, then 20 s for kube-router.
for ns in "$ns_default" "$ns_other"; do
  kubectl delete pod probe-vis -n "$ns" --ignore-not-found --now >/dev/null
  kubectl run probe-vis -n "$ns" --image=curlimages/curl:8.11.1 --restart=Never \
    --command -- sleep 300 >/dev/null
  kubectl wait -n "$ns" pod/probe-vis --for=condition=Ready --timeout=60s >/dev/null
done
sleep 20

# probe <from-ns> <host> -> body, or BLOCKED when curl fails/times out
probe() {
  kubectl exec -n "$1" probe-vis -- curl -sf -m 5 "http://$2:9090/greeter/greet" 2>/dev/null || echo BLOCKED
}
ok="Hello, Stranger!"
check "default pod -> hello (external)" "$ok" "$(probe "$ns_default" "$h_ext")"
check "default pod -> vis-project" "$ok" "$(probe "$ns_default" "$h_proj")"
check "default pod -> vis-namespace" "$ok" "$(probe "$ns_default" "$h_ns")"
check "other pod -> hello (external)" BLOCKED "$(probe "$ns_other" "$h_ext")"
check "other pod -> vis-project" BLOCKED "$(probe "$ns_other" "$h_proj")"
check "other pod -> vis-namespace" "$ok" "$(probe "$ns_other" "$h_ns")"
[ "$fail" = 0 ] || exit 1
