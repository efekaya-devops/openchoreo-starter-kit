#!/bin/bash
# Promotion to staging: promote the hello Component by applying a
# staging ReleaseBinding that pins the same ComponentRelease as the
# development binding (releaseName read from hello-development). Checks:
#   1. hello-staging reaches the Ready condition (Active binding).
#   2. the staging gateway endpoint returns HTTP 200.
# Idempotent: kubectl apply everywhere; re-runs pass on a cluster that
# already has hello. See docs/learn/promote-to-staging.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="hello promoted to staging (Ready, route, HTTP 200)"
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

# 1. Ensure the sample Component + Workload exist (same manifests as test 04).
kubectl apply -f platform/samples/hello/component.yaml
kubectl apply -f platform/samples/hello/workload.yaml

# 2. Wait for the development binding to be Ready and read its releaseName.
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
  exit 1
fi
release_name=$(kubectl get releasebinding hello-development -n default \
  -o jsonpath='{.spec.releaseName}')
if [ -z "$release_name" ]; then
  echo "FAIL: hello-development has no .spec.releaseName"
  exit 1
fi
echo "ok: hello-development Ready, releaseName=$release_name"

# 3. Render the staging ReleaseBinding template with that releaseName and apply.
sed "s/__RELEASE_NAME__/${release_name}/" \
  platform/samples/hello/releasebinding-staging.yaml.tmpl | kubectl apply -f -

# 4. Check 1: the staging binding reaches Ready (phase Active via condition).
echo "waiting for releasebinding/hello-staging to be Ready..."
deadline=$((SECONDS + 180))
ready=""
while [ "$SECONDS" -lt "$deadline" ]; do
  ready=$(kubectl get releasebinding hello-staging -n default \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  sleep 5
done
if [ "$ready" != "True" ]; then
  echo "FAIL: hello-staging not Ready within 180s (last status: '${ready:-}')"
  kubectl get releasebinding hello-staging -n default -o yaml 2>/dev/null | tail -20 || true
  exit 1
fi
echo "ok: hello-staging is Ready"

# 5. Resolve the staging route: HTTPRoutes carry label
# openchoreo.dev/component=hello; pick the one whose hostname is the staging host.
route_host=""
route_path=""
deadline=$((SECONDS + 60))
while [ "$SECONDS" -lt "$deadline" ]; do
  # First staging route as "host<TAB>path" (empty when none exists yet).
  route=$(kubectl get httproute -A -l openchoreo.dev/component=hello -o json 2>/dev/null \
    | jq -r '[.items[] | select(.spec.hostnames[0] // "" | startswith("staging"))][0]
        | "\(.spec.hostnames[0] // "")\t\(.spec.rules[0].matches[0].path.value // "")"' || true)
  route_host=$(printf '%s\n' "$route" | cut -f1)
  route_path=$(printf '%s\n' "$route" | cut -f2)
  [ -n "$route_host" ] && break
  sleep 5
done
if [ -z "$route_host" ]; then
  echo "FAIL: no staging HTTPRoute within 60s"
  exit 1
fi
echo "ok: staging route provisioned: ${route_host}${route_path}"

# 6. Check 2: curl the staging endpoint through the data-plane gateway, require 200.
# The gateway Service port name is listener-<port>; take the first port.
port=$(kubectl get svc gateway-default -n openchoreo-data-plane \
  -o jsonpath='{.spec.ports[0].port}' 2>/dev/null || true)
[ -n "$port" ] || port=19080

url="$(app_origin "$route_host" "$port")${route_path}/greeter/greet"
echo "curl $url"
code=$(curl -s -o /tmp/.05-body -w "%{http_code}" --retry 5 --retry-delay 2 "$url" || true)
body=$(head -c 80 /tmp/.05-body 2>/dev/null || true)
rm -f /tmp/.05-body
if [ "$code" != "200" ]; then
  echo "FAIL: expected HTTP 200 from $url, got $code (body: $body)"
  exit 1
fi
echo "ok: staging endpoint HTTP 200, body: $body"