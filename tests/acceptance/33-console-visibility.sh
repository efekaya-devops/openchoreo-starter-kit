#!/bin/bash
# Endpoint visibility chosen in the Create form: the console's
# Create form defaults a new endpoint to `visibility: ["external"]`. This test
# runs template:default/template-http-service twice, once with "external" and
# once with "project", and proves the choice reaches the gateway:
#   1. ss-ext (external): ReleaseBinding status carries externalURLs.http and
#      http://development-default.openchoreoapis.localhost:19080/ss-ext-http/
#      greeter/greet answers 200 (route programming lags, retried up to 60 s).
#   2. ss-prj (project): no externalURLs, and the same gateway path 404s.
# See docs/learn/self-service.md and docs/learn/endpoints.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="console-created external endpoint is reachable through the gateway"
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
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }

cleanup() {
  kubectl delete component ss-ext -n default --ignore-not-found --wait=true >/dev/null 2>&1 || true
  kubectl delete component ss-prj -n default --ignore-not-found --wait=true >/dev/null 2>&1 || true
  kubectl delete workload ss-ext-workload -n default --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete workload ss-prj-workload -n default --ignore-not-found >/dev/null 2>&1 || true
  return 0
}

# 0. Clear leftovers from a previous failed run so this run starts clean.
if kubectl get component ss-ext -n default >/dev/null 2>&1 \
  || kubectl get component ss-prj -n default >/dev/null 2>&1; then
  echo "note: deleting leftovers from a previous run"
  cleanup
  sleep 10
fi

# 1. Log in exactly the way the browser does.
source tests/lib/console.sh
console_login || { echo "FAIL: console_login did not produce both tokens"; exit 1; }
echo "ok: console_login exported CONSOLE_TOKEN and OC_TOKEN"

# 2. Two scaffolder tasks, identical but for the endpoint visibility.
ss_values() { # <component-name> <visibility>
  jq -n --arg name "$1" --argjson vis "$2" '{
    project_namespace: {namespace_name: "default", project_name: "default"},
    component_name: $name,
    buildAndDeploy: {
      deploymentSource: "deploy-from-image",
      containerImage: "ghcr.io/openchoreo/samples/greeter-service:latest",
      autoDeploy: true
    },
    workloadDetails: {
      ctdParameters: {health: {path: "/greeter/greet", port: 9090}},
      endpoints: {http: {type: "HTTP", port: 9090, visibility: $vis}},
      envVars: [],
      fileMounts: [],
      traits: []
    }
  }'
}
console_run template:default/template-http-service "$(ss_values ss-ext '["external"]')" \
  || { echo "FAIL: scaffolder task for ss-ext did not complete"; exit 1; }
echo "ok: scaffolder task for ss-ext completed"
console_run template:default/template-http-service "$(ss_values ss-prj '["project"]')" \
  || { echo "FAIL: scaffolder task for ss-prj did not complete"; exit 1; }
echo "ok: scaffolder task for ss-prj completed"

# 3. Both ReleaseBindings render and go Ready.
kubectl wait releasebinding/ss-ext-development -n default --for=condition=Ready --timeout=180s
echo "ok: releasebinding ss-ext-development is Ready"
kubectl wait releasebinding/ss-prj-development -n default --for=condition=Ready --timeout=180s
echo "ok: releasebinding ss-prj-development is Ready"

# 4. The Workload kept the visibility the form asked for.
vis_of() {
  kubectl get workload "$1-workload" -n default \
    -o jsonpath='{.spec.endpoints.http.visibility}'
}
[ "$(vis_of ss-ext)" = "[\"external\"]" ] \
  || { echo "FAIL: ss-ext-workload http visibility is '$(vis_of ss-ext)', expected [\"external\"]"; exit 1; }
echo "ok: ss-ext-workload http visibility is [\"external\"]"
[ "$(vis_of ss-prj)" = "[\"project\"]" ] \
  || { echo "FAIL: ss-prj-workload http visibility is '$(vis_of ss-prj)', expected [\"project\"]"; exit 1; }
echo "ok: ss-prj-workload http visibility is [\"project\"]"

# 5. External endpoints publish externalURLs; project ones do not.
ext_urls=$(kubectl get releasebinding/ss-ext-development -n default \
  -o jsonpath='{.status.endpoints[0].externalURLs.http}')
[ -n "$ext_urls" ] || {
  echo "FAIL: releasebinding ss-ext-development has no status.endpoints[0].externalURLs.http"
  kubectl get releasebinding/ss-ext-development -n default -o jsonpath='{.status.endpoints}' 2>/dev/null; echo
  exit 1
}
echo "ok: ss-ext-development externalURLs.http is $ext_urls"

prj_urls=$(kubectl get releasebinding/ss-prj-development -n default \
  -o jsonpath='{.status.endpoints[0].externalURLs.http}')
[ -z "$prj_urls" ] \
  || { echo "FAIL: releasebinding ss-prj-development has externalURLs.http '$prj_urls', expected none"; exit 1; }
echo "ok: ss-prj-development has no externalURLs.http"

# 6. The gateway: only the external one is routed. Route programming lags the
# ReleaseBinding, so retry up to 60 s before calling a 404 a failure.
gw=$(app_url development default)
deadline=$((SECONDS + 60))
code=""
while [ "$SECONDS" -lt "$deadline" ]; do
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 "$gw/ss-ext-http/greeter/greet" || true)
  [ "$code" = "200" ] && break
  sleep 5
done
if [ "$code" != "200" ]; then
  echo "FAIL: gateway $gw/ss-ext-http/greeter/greet answered '$code' after 60s, expected 200"
  exit 1
fi
echo "ok: gateway $gw/ss-ext-http/greeter/greet answered 200"

code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 "$gw/ss-prj-http/greeter/greet" || true)
[ "$code" = "404" ] \
  || { echo "FAIL: gateway $gw/ss-prj-http/greeter/greet answered '$code', expected 404"; exit 1; }
echo "ok: gateway $gw/ss-prj-http/greeter/greet answered 404"