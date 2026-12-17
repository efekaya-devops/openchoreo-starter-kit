#!/bin/bash
# Sample service reachable through the gateway: apply the hello Component +
# Workload (idempotent), wait for the development ReleaseBinding to be Ready,
# resolve the gateway host/path from the platform-created HTTPRoute, then curl
# the endpoint through the data-plane gateway and require HTTP 200.
# See docs/learn/gateway.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="hello reachable through the gateway (HTTP 200)"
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

# 1. Deploy (or re-apply) the sample service.
kubectl apply -f platform/samples/hello/component.yaml
kubectl apply -f platform/samples/hello/workload.yaml

echo "waiting for releasebinding/hello-development to be Ready..."
deadline=$((SECONDS + 180))
ready=""
while [ "$SECONDS" -lt "$deadline" ]; do
  ready=$(kubectl get releasebinding hello-development -n default \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  sleep 5
done
if [ "$ready" != "True" ]; then
  echo "FAIL: hello-development not Ready within 180s (last status: '${ready:-}')"
  kubectl get releasebinding hello-development -n default -o yaml 2>/dev/null | tail -20 || true
  exit 1
fi
echo "ok: hello-development is Ready"

# 2. Verify the route is provisioned: the platform creates an HTTPRoute
# labelled openchoreo.dev/component=hello in a per-binding dp-* namespace.
route_ns=""
deadline=$((SECONDS + 60))
while [ "$SECONDS" -lt "$deadline" ]; do
  route_ns=$(kubectl get httproute -A -l openchoreo.dev/component=hello \
    -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)
  [ -n "$route_ns" ] && break
  sleep 5
done
if [ -z "$route_ns" ]; then
  echo "FAIL: no HTTPRoute with label openchoreo.dev/component=hello within 60s"
  exit 1
fi

host=$(kubectl get httproute -n "$route_ns" \
  -o jsonpath='{.items[0].spec.hostnames[0]}')
path=$(kubectl get httproute -n "$route_ns" \
  -o jsonpath='{.items[0].spec.rules[0].matches[0].path.value}')
if [ -z "$host" ] || [ -z "$path" ]; then
  echo "FAIL: could not resolve hostname/path from HTTPRoute in $route_ns"
  exit 1
fi
echo "ok: route provisioned: $host$path (HTTPRoute in $route_ns)"

# The data-plane gateway-default Service exposes the service port (19080;
# its port name is listener-<port>, so take the first port).
port=$(kubectl get svc gateway-default -n openchoreo-data-plane \
  -o jsonpath='{.spec.ports[0].port}' 2>/dev/null || true)
[ -n "$port" ] || port=19080

# 3. Curl the endpoint through the gateway, require HTTP 200.
url="$(app_origin "$host" "$port")${path}/greeter/greet"
echo "curl $url"
code=$(curl -s -o /tmp/.04-body -w "%{http_code}" --retry 5 --retry-delay 2 "$url" || true)
body=$(head -c 80 /tmp/.04-body 2>/dev/null || true)
rm -f /tmp/.04-body
if [ "$code" != "200" ]; then
  echo "FAIL: expected HTTP 200 from $url, got $code (body: $body)"
  exit 1
fi
echo "ok: HTTP 200, body: $body"