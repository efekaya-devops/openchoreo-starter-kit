#!/bin/bash
# Deploy the built image: apply the Component from
# platform/samples/built/component.yaml (autoDeploy + ClusterWorkflow
# dockerfile-builder), make sure the image from test 07 exists, wait for
# the running workload in development to be Ready, then curl the endpoint
# through the data-plane gateway and require HTTP 200.
# See docs/learn/deploy-built-image.md.
#
# The image is proven to be the built one: the platform-generated Workload
# `built-workload` carries an image from the local registry
# (host.k3d.internal:10082/...). A build only exists if this test already
# ran after test 07, so when the image is missing we delegate to
# tests/acceptance/07-build-buildpacks.sh instead of duplicating its
# WorkflowRun polling (a failed build must not leave an Error pod in
# workflows-default, or test 00 breaks).
#
# Readiness is read from the ReleaseBinding (ResourcesReady/Ready) and the
# rendered Deployment: the Workload kind itself is only the build's output
# descriptor and has no .status at all.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="built image deployed and reachable (HTTP 200)"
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

MANIFEST=platform/samples/built/component.yaml
WORKLOAD=built-workload
RB=built-development
ENV=development

# 1. Apply the Component (idempotent).
kubectl apply -f "$MANIFEST"

# 2. Make sure an image exists. Cold build measured ~7 min, warm ~1.5 min.
image=""
deadline=$((SECONDS + 60))
while [ "$SECONDS" -lt "$deadline" ]; do
  image=$(kubectl get workload "$WORKLOAD" -n default \
    -o jsonpath='{.spec.container.image}' 2>/dev/null || true)
  case "$image" in
    "$REGISTRY_HOST"/*) break ;;
  esac
  sleep 5
done
case "$image" in
  "$REGISTRY_HOST"/*)
    echo "ok: workload/$WORKLOAD image=$image (built image)"
    ;;
  *)
    echo "no built image yet (image='${image:-<none>}'); running test 07 to build it"
    ACC_CHILD=1 bash tests/acceptance/07-build-buildpacks.sh
    image=$(kubectl get workload "$WORKLOAD" -n default \
      -o jsonpath='{.spec.container.image}' 2>/dev/null || true)
    case "$image" in
      "$REGISTRY_HOST"/*) echo "ok: workload/$WORKLOAD image=$image (built image)" ;;
      *) echo "FAIL: workload/$WORKLOAD image '${image:-<none>}' is not from the local registry"; exit 1 ;;
    esac
    ;;
esac

# 3. Wait for the running workload in development to be Ready. The rendered
# Deployment is labelled openchoreo.dev/component + /environment.
echo "waiting for the $ENV deployment of component/built to be Ready..."
deadline=$((SECONDS + 300))
ready=""
while [ "$SECONDS" -lt "$deadline" ]; do
  ready=$(kubectl get deployment -A \
    -l openchoreo.dev/component=built,openchoreo.dev/environment=$ENV \
    -o jsonpath='{.items[0].status.readyReplicas}/{.items[0].status.replicas}' 2>/dev/null || true)
  [ "$ready" = "1/1" ] && break
  sleep 5
done
if [ "$ready" != "1/1" ]; then
  echo "FAIL: no Ready $ENV deployment for component/built within 300s (readyReplicas/replicas: '${ready:-none}')"
  kubectl get releasebinding "$RB" -n default \
    -o json | jq -c '[.status.conditions[]? | {type, status, reason, message}]' || true
  exit 1
fi
echo "ok: $ENV deployment is 1/1 Ready (ready=$ready)"

rb_ready=$(kubectl get releasebinding "$RB" -n default \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
if [ "$rb_ready" != "True" ]; then
  echo "FAIL: releasebinding/$RB Ready='${rb_ready:-<none>}'"
  exit 1
fi
echo "ok: releasebinding/$RB is Ready"

# 4. Resolve the public endpoint from the ReleaseBinding status: the
# platform reports the gateway host, path and port for every endpoint.
endpoint_json=$(kubectl get releasebinding "$RB" -n default \
  -o json | jq -c '[.status.endpoints[]? | select(.externalURLs.http != null)][0] // empty')
if [ -z "$endpoint_json" ]; then
  echo "FAIL: releasebinding/$RB has no HTTP endpoint in .status.endpoints"
  exit 1
fi
host=$(printf '%s' "$endpoint_json" | jq -r '.externalURLs.http.host')
port=$(printf '%s' "$endpoint_json" | jq -r '.externalURLs.http.port')
path=$(printf '%s' "$endpoint_json" | jq -r '.externalURLs.http.path')
name=$(printf '%s' "$endpoint_json" | jq -r '.name')
if [ -z "$host" ] || [ "$host" = "null" ] || [ -z "$path" ] || [ "$path" = "null" ]; then
  echo "FAIL: could not read host/path from endpoint '$name'"
  exit 1
fi
echo "ok: endpoint $name -> http://${host}:${port}${path}"

# 5. Curl the endpoint through the gateway, require HTTP 200.
url="$(app_origin "$host" "$port")${path}/greeter/greet"
echo "curl $url"
body_file=".08-body.$$"
code=$(curl -s -o "$body_file" -w "%{http_code}" --retry 5 --retry-delay 2 "$url" || true)
body=$(head -c 80 "$body_file" 2>/dev/null || true)
rm -f "$body_file"
if [ "$code" != "200" ]; then
  echo "FAIL: expected HTTP 200 from $url, got $code (body: $body)"
  exit 1
fi
if [ -z "$body" ]; then
  echo "FAIL: HTTP 200 from $url but empty body"
  exit 1
fi
echo "ok: HTTP 200, body: $body"