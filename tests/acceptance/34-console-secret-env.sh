#!/bin/bash
# A secret env var chosen in the Create form reaches the pod:
# the developer picks a SecretReference in the form, the platform team made
# the reference, and the value from OpenBao arrives in the pod. This test
# writes a random value to OpenBao (key console-secret, separate from test
# 22's demo-secret), applies the SecretReference console-secret, runs
# template:default/template-http-service with envVars
# [{"key":"APP_TOKEN","valueFrom":{"secretKeyRef":{"name":"console-secret",
# "key":"token"}}}] and asserts printenv APP_TOKEN equals the value.
# NB the env var name field is "key", not "name": the OpenChoreo API drops
# "name" and leaves key empty, which breaks the ExternalSecret render.
# See docs/learn/secrets.md and docs/learn/self-service.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="console-created component gets the OpenBao value as APP_TOKEN"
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

cleanup() {
  # Leave demo-secret (test 22) alone.
  kubectl delete component ss-secret -n default --ignore-not-found --wait=true >/dev/null 2>&1 || true
  kubectl delete workload ss-secret-workload -n default --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete secretreference console-secret -n default --ignore-not-found >/dev/null 2>&1 || true
  return 0
}

# 0. Clear leftovers from a previous failed run so this run starts clean.
if kubectl get component ss-secret -n default >/dev/null 2>&1; then
  echo "note: deleting leftovers from a previous run"
  cleanup
  sleep 10
fi

# 1. Write a fresh value BEFORE anything references it (an ExternalSecret
# created before its OpenBao key exists backs off; docs/learn/secrets.md).
val="tok-$(date +%s)-$RANDOM"
kubectl exec -n openbao openbao-0 -- sh -c "BAO_TOKEN=root bao kv put secret/console-secret value='$val'" >/dev/null
echo "ok: value written to secret/console-secret"

# 2. SecretReference first: the ReleaseBinding reads it at render time.
kubectl apply -f platform/samples/secrets/console-secretreference.yaml
kubectl get secretreference console-secret -n default >/dev/null \
  || { echo "FAIL: secretreference console-secret was not applied"; exit 1; }
echo "ok: SecretReference console-secret applied"

# 3. Log in exactly the way the browser does, then run the golden path with a
# secret env var. The browser form writes "name" for the env var; the OpenChoreo
# API DTO takes "key" and drops "name", so the API payload must use "key"
# (measured 2026-12-12 on v1.3.4, see docs/learn/self-service.md).
source tests/lib/console.sh
console_login || { echo "FAIL: console_login did not produce both tokens"; exit 1; }
echo "ok: console_login exported CONSOLE_TOKEN and OC_TOKEN"

values=$(jq -n '{
  project_namespace: {namespace_name: "default", project_name: "default"},
  component_name: "ss-secret",
  buildAndDeploy: {
    deploymentSource: "deploy-from-image",
    containerImage: "ghcr.io/openchoreo/samples/greeter-service:latest",
    autoDeploy: true
  },
  workloadDetails: {
    ctdParameters: {health: {path: "/greeter/greet", port: 9090}},
    endpoints: {http: {type: "HTTP", port: 9090, visibility: ["project"]}},
    envVars: [{key: "APP_TOKEN",
               valueFrom: {secretKeyRef: {name: "console-secret", key: "token"}}}],
    fileMounts: [],
    traits: []
  }
}')
console_run template:default/template-http-service "$values" \
  || { echo "FAIL: scaffolder task for ss-secret did not complete"; exit 1; }
echo "ok: scaffolder task for ss-secret completed"

# 4. ReleaseBinding renders and goes Ready.
kubectl wait releasebinding/ss-secret-development -n default --for=create --timeout=60s
kubectl wait releasebinding/ss-secret-development -n default --for=condition=Ready --timeout=180s \
  || { echo "FAIL: ss-secret-development was not Ready within 180s"; exit 1; }
echo "ok: releasebinding ss-secret-development is Ready"

# 5. Find the data-plane namespace and the pod.
ns=""
deadline=$((SECONDS + 60))
while [ "$SECONDS" -lt "$deadline" ]; do
  ns=$(kubectl get ns -l openchoreo.dev/namespace=default,openchoreo.dev/project=default,openchoreo.dev/environment=development \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  [ -n "$ns" ] && break
  sleep 3
done
[ -n "$ns" ] || { echo "FAIL: no data-plane namespace for project default / development"; exit 1; }

# 6. Wait for a Running pod. If it sits in CreateContainerConfigError, its
# ExternalSecret backs off (M2): force-sync it and wait again.
pod=""
synced_once=0
deadline=$((SECONDS + 180))
while [ "$SECONDS" -lt "$deadline" ]; do
  pod=$(kubectl get pod -n "$ns" -l openchoreo.dev/component=ss-secret \
    -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' \
    2>/dev/null | awk 'NF==1{print $1; exit}' || true)
  [ -n "$pod" ] && break
  reason=$(kubectl get pod -n "$ns" -l openchoreo.dev/component=ss-secret \
    -o jsonpath='{.items[0].status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)
  if [ "$reason" = "CreateContainerConfigError" ] && [ "$synced_once" = "0" ]; then
    for es in $(kubectl get externalsecret -n "$ns" -l openchoreo.dev/component=ss-secret \
      -o name 2>/dev/null || true); do
      kubectl annotate -n "$ns" "$es" "force-sync=$(date +%s)" --overwrite >/dev/null || true
    done
    synced_once=1
    echo "ok: pod in CreateContainerConfigError; force-synced the ExternalSecret(s), waiting again"
  fi
  sleep 3
done
[ -n "$pod" ] || { echo "FAIL: no Running ss-secret pod in $ns within 180s"; exit 1; }
echo "ok: pod $pod Running"

# 7. The env var equals the value written to OpenBao, byte for byte.
got=""
deadline=$((SECONDS + 120))
while [ "$SECONDS" -lt "$deadline" ]; do
  got=$(kubectl exec -n "$ns" "$pod" -- printenv APP_TOKEN 2>/dev/null || true)
  [ "$got" = "$val" ] && break
  sleep 5
done
if [ "$got" != "$val" ]; then
  echo "FAIL: APP_TOKEN in $pod is not the value written (expected $val, got '${got}')"
  exit 1
fi
echo "ok: APP_TOKEN = $val inside $pod"