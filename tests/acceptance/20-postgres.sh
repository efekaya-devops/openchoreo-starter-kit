#!/bin/bash
# Managed Postgres in development: Resource dbdemo-postgres is
# pinned to development by a ResourceReleaseBinding, and the dbdemo worker gets
# DB_HOST/DB_PORT/DB_USER/DB_PASSWORD/DB_NAME through envBindings. Checks:
#   1. both bindings reach Ready.
#   2. the five env vars exist in the consumer pod with the expected values.
#   3. SELECT 1 through those env vars, run in the consumer pod, prints 1.
# Idempotent: kubectl apply everywhere; the pin is re-read each run.
# The password is never printed. See docs/learn/postgres.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="managed Postgres answers SELECT 1 from the consumer pod"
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

# 1. Apply the Resource and the consumer.
kubectl apply -f platform/samples/postgres/resource.yaml
kubectl apply -f platform/samples/postgres/dbdemo.yaml

# 2. Wait for the Resource controller to cut a release, then pin it.
deadline=$((SECONDS + 120))
rel=""
while [ "$SECONDS" -lt "$deadline" ]; do
  rel=$(kubectl get resource dbdemo-postgres -n default \
    -o jsonpath='{.status.latestRelease.name}' 2>/dev/null || true)
  [ -n "$rel" ] && break
  sleep 5
done
[ -n "$rel" ] || { echo "FAIL: no status.latestRelease on resource/dbdemo-postgres within 120s"; exit 1; }
echo "ok: latest ResourceRelease=$rel"
sed "s/__RESOURCE_RELEASE__/${rel}/" \
  platform/samples/postgres/resourcereleasebinding-development.yaml.tmpl | kubectl apply -f -

# 3. Wait for the database binding, then the consumer binding.
wait_ready resourcereleasebinding/dbdemo-postgres-development 300
echo "ok: resourcereleasebinding/dbdemo-postgres-development Ready"
wait_ready releasebinding/dbdemo-development 300
echo "ok: releasebinding/dbdemo-development Ready"

# 4. Resolve the data-plane namespace and the consumer pod.
ns=$(kubectl get ns -l openchoreo.dev/namespace=default,openchoreo.dev/project=default,openchoreo.dev/environment=development \
  -o jsonpath='{.items[0].metadata.name}')
[ -n "$ns" ] || { echo "FAIL: no development data-plane namespace"; exit 1; }
deadline=$((SECONDS + 120))
pod=""
# On a fresh cluster the Component exists before the database binding, so the first
# pod has no DB_* and is replaced after the binding resolves: wait for a pod with DB_HOST.
while [ "$SECONDS" -lt "$deadline" ]; do
  pod=""
  for p in $(kubectl get pod -n "$ns" -l openchoreo.dev/component=dbdemo \
      --field-selector=status.phase=Running -o name 2>/dev/null | cut -d/ -f2); do
    kubectl exec -n "$ns" "$p" -- sh -c 'test -n "$DB_HOST"' 2>/dev/null && { pod=$p; break; }
  done
  [ -n "$pod" ] && break
  sleep 5
done
[ -n "$pod" ] || { echo "FAIL: no Running dbdemo pod with DB_HOST in $ns within 120s"; exit 1; }
echo "ok: consumer pod $ns/$pod"

# 5. The five env vars: present, and the three literals as expected.
# Values go through a variable per name so DB_PASSWORD is only checked for non-empty.
for v in DB_HOST DB_PORT DB_USER DB_PASSWORD DB_NAME; do
  kubectl exec -n "$ns" "$pod" -- sh -c "test -n \"\$$v\"" \
    || { echo "FAIL: $v missing or empty in $pod"; exit 1; }
done
want_host=$(kubectl get resourcereleasebinding dbdemo-postgres-development -n default \
  -o jsonpath='{.status.outputs[?(@.name=="host")].value}')
[ -n "$want_host" ] || { echo "FAIL: binding has no host output"; exit 1; }
[ "$(kubectl exec -n "$ns" "$pod" -- printenv DB_NAME)" = "appdb" ] || { echo "FAIL: DB_NAME != appdb"; exit 1; }
[ "$(kubectl exec -n "$ns" "$pod" -- printenv DB_PORT)" = "5432" ] || { echo "FAIL: DB_PORT != 5432"; exit 1; }
[ "$(kubectl exec -n "$ns" "$pod" -- printenv DB_HOST)" = "$want_host" ] || { echo "FAIL: DB_HOST != binding host output"; exit 1; }
echo "ok: five env vars present (DB_NAME=appdb DB_PORT=5432 DB_HOST=$want_host)"

# 6. SELECT 1 from the consumer pod, using only the injected env vars.
out=$(kubectl exec -n "$ns" "$pod" -- sh -c \
  'PGPASSWORD="$DB_PASSWORD" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -tAc "SELECT 1"')
if [ "$out" != "1" ]; then
  echo "FAIL: SELECT 1 printed '$out'"
  exit 1
fi
echo "ok: SELECT 1 from $pod prints 1"
