#!/bin/bash
# Postgres from the console: a scaffolder task runs the Postgres
# resource template and creates Resource ss-db (type postgres). The task makes
# no binding, so the test does what "Configure & Deploy" does in the console:
# PUT /api/openchoreo/update-resource-release-binding (creates
# ss-db-development, pinned to the Resource's latest release). Waits for the
# Resource and the binding to be Ready (max 300 s). The EXIT trap deletes
# them and waits until the data-plane objects are gone (max 180 s).
# See docs/learn/self-service.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

WHAT="console scaffolder creates a Ready Postgres Resource (ss-db)"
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

leftovers() {
  kubectl get statefulset,service,configmap,secret -A -l openchoreo.dev/resource=ss-db -o name 2>/dev/null || true
}
cleanup() {
  kubectl delete resourcereleasebinding ss-db-development -n default --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  kubectl delete resource ss-db -n default --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  local deadline=$((SECONDS + 180))
  while [ "$SECONDS" -lt "$deadline" ] && [ -n "$(leftovers)" ]; do sleep 3; done
  [ -z "$(leftovers)" ] || echo "WARN: data-plane objects of ss-db still present after 180s"
  return 0
}

# Start clean.
cleanup

source tests/lib/console.sh
console_login || { echo "FAIL: console_login did not produce both tokens"; exit 1; }
echo "ok: console_login exported CONSOLE_TOKEN and OC_TOKEN"

# parameters is {}: both fields (database, initSQL) have schema defaults.
values='{"project_namespace":{"namespace_name":"default","project_name":"default"},"resource_name":"ss-db","parameters":{}}'
console_run template:openchoreo-cluster/template-resource-postgres "$values" \
  || { echo "FAIL: scaffolder task for ss-db did not complete"; exit 1; }
echo "ok: scaffolder task for ss-db completed"

kind=$(kubectl get resource ss-db -n default -o jsonpath='{.spec.type.kind}/{.spec.type.name}' 2>/dev/null || true)
[ "$kind" = "ClusterResourceType/postgres" ] \
  || { echo "FAIL: resource ss-db type is '${kind:-<none>}', expected ClusterResourceType/postgres"; exit 1; }
echo "ok: resource ss-db has type postgres"

rel=""; deadline=$((SECONDS + 120))
while [ "$SECONDS" -lt "$deadline" ]; do
  rel=$(kubectl get resource ss-db -n default -o jsonpath='{.status.latestRelease.name}' 2>/dev/null || true)
  [ -n "$rel" ] && break
  sleep 3
done
[ -n "$rel" ] || { echo "FAIL: no status.latestRelease on resource/ss-db within 120s"; exit 1; }
kubectl wait resource/ss-db -n default --for=condition=Ready --timeout=300s >/dev/null \
  || { echo "FAIL: resource ss-db not Ready"; exit 1; }
echo "ok: resource ss-db is Ready (release $rel)"

# What the console's Configure & Deploy sends (upstream router.ts v1.3.4 PUT /update-resource-release-binding).
body=$(jq -n --arg r "$rel" '{resourceName:"ss-db",projectName:"default",namespaceName:"default",environment:"development",releaseName:$r}')
code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT "$CONSOLE_URL/api/openchoreo/update-resource-release-binding" \
  -H "Authorization: Bearer $CONSOLE_TOKEN" -H "x-openchoreo-token: $OC_TOKEN" \
  -H 'Content-Type: application/json' -d "$body")
[ "$code" = "200" ] || { echo "FAIL: update-resource-release-binding returned HTTP $code"; exit 1; }
echo "ok: console created binding ss-db-development"

kubectl wait resourcereleasebinding/ss-db-development -n default --for=condition=Ready --timeout=300s >/dev/null \
  || { echo "FAIL: resourcereleasebinding ss-db-development not Ready"; kubectl get resourcereleasebinding ss-db-development -n default -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' || true; exit 1; }
echo "ok: resourcereleasebinding ss-db-development is Ready"

# The database pod starts under Pod Security baseline.
phase=""; deadline=$((SECONDS + 120))
while [ "$SECONDS" -lt "$deadline" ]; do
  phase=$(kubectl get pod -A -o json | jq -r '[.items[]|select(.metadata.name|startswith("r-ss-db-development-"))][0].status.phase // empty')
  [ "$phase" = "Running" ] && break
  sleep 3
done
[ "$phase" = "Running" ] || { echo "FAIL: no Running Postgres pod for ss-db (phase '${phase:-none}')"; exit 1; }
echo "ok: Postgres pod for ss-db is Running"
