#!/bin/bash
# Console Create button: a Backstage scaffolder task - not a
# kubectl apply - creates an http-service end to end. The helper
# tests/lib/console.sh logs in like the browser, runs
# template:default/template-http-service with the user token in
# secrets.OPENCHOREO_USER_TOKEN; the openchoreo:component:create action
# POSTs the Component and Workload to the OpenChoreo API. Checks:
#   1. component ss-http has componentType deployment/http-service.
#   2. releasebinding ss-http-development goes Ready.
#   3. a probe pod in the project's development namespace gets
#      "Hello, Stranger!" from the endpoint on port 9090.
# See docs/learn/self-service.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="console scaffolder creates ss-http end to end"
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

NS_DEFAULT=""
PROBE_POD=probe-ss
cleanup() {
  if [ -n "$NS_DEFAULT" ]; then
    kubectl delete pod "$PROBE_POD" -n "$NS_DEFAULT" --ignore-not-found --now >/dev/null 2>&1 || true
  fi
  kubectl delete component ss-http -n default --ignore-not-found --wait=true >/dev/null 2>&1 || true
  kubectl delete workload ss-http-workload -n default --ignore-not-found >/dev/null 2>&1 || true
  return 0
}

# 0. Clear any leftover from a previous failed run so this run starts clean.
if kubectl get component ss-http -n default >/dev/null 2>&1; then
  echo "note: deleting leftover component ss-http from a previous run"
  kubectl delete component ss-http -n default --ignore-not-found --wait=true --timeout=180s >/dev/null
  kubectl delete workload ss-http-workload -n default --ignore-not-found >/dev/null
fi

# 1. Log in exactly the way the browser does.
source tests/lib/console.sh
console_login || { echo "FAIL: console_login did not produce both tokens"; exit 1; }
echo "ok: console_login exported CONSOLE_TOKEN and OC_TOKEN"

# 2. Run the verified template values with component name ss-http.
values=$(jq -n '{
  project_namespace: {namespace_name: "default", project_name: "default"},
  component_name: "ss-http",
  buildAndDeploy: {
    deploymentSource: "deploy-from-image",
    containerImage: "ghcr.io/openchoreo/samples/greeter-service:latest",
    autoDeploy: true
  },
  workloadDetails: {
    ctdParameters: {health: {path: "/greeter/greet", port: 9090}},
    endpoints: {http: {type: "HTTP", port: 9090, visibility: ["project"]}},
    envVars: [],
    fileMounts: [],
    traits: []
  }
}')
console_run template:default/template-http-service "$values" \
  || { echo "FAIL: scaffolder task did not complete"; exit 1; }
echo "ok: scaffolder task completed"

# 3. The action created the Component with the http-service type.
ct=$(kubectl get component ss-http -n default -o jsonpath='{.spec.componentType.name}')
[ "$ct" = "deployment/http-service" ] \
  || { echo "FAIL: component ss-http componentType.name is '$ct', expected deployment/http-service"; exit 1; }
echo "ok: component ss-http type is deployment/http-service"

# 4. The ReleaseBinding renders and goes Ready.
kubectl wait releasebinding/ss-http-development -n default --for=condition=Ready --timeout=180s
echo "ok: releasebinding ss-http-development is Ready"

# 5. Probe from a pod inside the project's development namespace.
deadline=$((SECONDS + 60))
while [ "$SECONDS" -lt "$deadline" ]; do
  NS_DEFAULT=$(kubectl get ns -l openchoreo.dev/project=default,openchoreo.dev/environment=development \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  [ -n "$NS_DEFAULT" ] && break
  sleep 3
done
[ -n "$NS_DEFAULT" ] || { echo "FAIL: no data-plane namespace for project default / development"; exit 1; }

host=$(kubectl get releasebinding/ss-http-development -n default \
  -o jsonpath='{.status.endpoints[0].serviceURL.host}')
[ -n "$host" ] || { echo "FAIL: no serviceURL.host in ss-http-development status"; exit 1; }
echo "ok: endpoint host $host"

# A fresh pod is refused for a few seconds by k3s kube-router: wait Ready,
# then 20 s. The greeter image has busybox wget.
kubectl delete pod "$PROBE_POD" -n "$NS_DEFAULT" --ignore-not-found --now >/dev/null 2>&1 || true
kubectl run "$PROBE_POD" -n "$NS_DEFAULT" --image=ghcr.io/openchoreo/samples/greeter-service:latest \
  --restart=Never --command -- sleep 300 >/dev/null
kubectl wait -n "$NS_DEFAULT" "pod/$PROBE_POD" --for=condition=Ready --timeout=60s >/dev/null
sleep 20

body=$(kubectl exec -n "$NS_DEFAULT" "$PROBE_POD" -- \
  wget -q -T 5 -O- "http://$host:9090/greeter/greet" 2>/dev/null || true)
if [ "$body" != "Hello, Stranger!" ]; then
  echo "FAIL: probe in $NS_DEFAULT got '${body:-<nothing>}' from http://$host:9090/greeter/greet"
  exit 1
fi
echo "ok: pod in $NS_DEFAULT -> http://$host:9090/greeter/greet answered '$body'"
