#!/bin/bash
# Postgres in staging and production: one Resource, one
# ResourceReleaseBinding per environment, each with its own settings
# (persistenceEnabled, retainPolicy). Checks:
#   1. database and dbdemo bindings are Ready in development, staging, production.
#   2. retainPolicy: production Retain, development and staging Delete.
#   3. SELECT 1 works from the consumer pod in staging and production.
#   4. staging and production have a Bound data-... PVC.
#   5. a table written in production survives a restart of its Postgres pod.
# Never deletes a binding or the Resource: a Retain binding would hang in
# Terminating by design. Idempotent. See docs/learn/postgres.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="Postgres bound in development, staging and production"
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

# production can live on the second data plane `prod`, so the
# production queries below must follow the environment to that cluster.
# PK holds a kubeconfig flag prefix ("" on a single-cluster install); set
# PK="$PRODPK" before any production-plane query and use kp instead of kubectl.
PROD_KUBE="${PROD_KUBECONFIG:-$HOME/.kube/k3d-openchoreo-prod.yaml}"
PRODPK=""
plane=$(kubectl get environment production -n default \
  -o jsonpath='{.spec.dataPlaneRef.name}' 2>/dev/null || true)
if [ "$plane" = "prod" ]; then
  [ -f "$PROD_KUBE" ] || { echo "FAIL: production is on data plane prod but kubeconfig $PROD_KUBE is missing"; exit 1; }
  PRODPK="--kubeconfig $PROD_KUBE"
fi
PK=""
kp() {
  # shellcheck disable=SC2086  # PK is an intentional kubectl argument prefix
  kubectl $PK "$@"
}

# 1. Development first (applies and pins the Resource, consumer and dev binding).
ACC_CHILD=1 bash tests/acceptance/20-postgres.sh >/dev/null || { echo "FAIL: tests/acceptance/20-postgres.sh"; exit 1; }
echo "ok: development (test 20) passes"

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

# 2. Database bindings, pinned to the same ResourceRelease as development.
rel=$(kubectl get resource dbdemo-postgres -n default -o jsonpath='{.status.latestRelease.name}')
[ -n "$rel" ] || { echo "FAIL: no status.latestRelease on resource/dbdemo-postgres"; exit 1; }
for e in staging production; do
  sed "s/__RESOURCE_RELEASE__/${rel}/" \
    "platform/samples/postgres/resourcereleasebinding-$e.yaml.tmpl" | kubectl apply -f -
done
for e in staging production; do
  wait_ready "resourcereleasebinding/dbdemo-postgres-$e" 300
  echo "ok: resourcereleasebinding/dbdemo-postgres-$e Ready"
done

# 3. Consumer bindings, pinned to the release of dbdemo-development.
crel=$(kubectl get releasebinding dbdemo-development -n default -o jsonpath='{.spec.releaseName}')
[ -n "$crel" ] || { echo "FAIL: dbdemo-development has no .spec.releaseName"; exit 1; }
for e in staging production; do
  sed "s/__RELEASE_NAME__/${crel}/" \
    "platform/samples/postgres/dbdemo-releasebinding-$e.yaml.tmpl" | kubectl apply -f -
done
for e in staging production; do
  wait_ready "releasebinding/dbdemo-$e" 300
  echo "ok: releasebinding/dbdemo-$e Ready"
done

# 4. retainPolicy per environment.
for pair in development:Delete staging:Delete production:Retain; do
  e=${pair%%:*}; want=${pair##*:}
  got=$(kubectl get resourcereleasebinding "dbdemo-postgres-$e" -n default -o jsonpath='{.spec.retainPolicy}')
  [ "$got" = "$want" ] || { echo "FAIL: $e retainPolicy is '$got', want $want"; exit 1; }
done
echo "ok: retainPolicy development=Delete staging=Delete production=Retain"

# select1 <ns> <pod>: SELECT 1 from the consumer, using only the injected env vars.
# Runs against whatever cluster PK currently points at.
select1() {
  kp exec -n "$1" "$2" -- sh -c \
    'PGPASSWORD="$DB_PASSWORD" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -tAc "$0"' "${3:-SELECT 1}"
}

# 5. Per environment: consumer pod, SELECT 1, Bound PVC.
for e in staging production; do
  PK=""
  [ "$e" = "production" ] && PK="$PRODPK"
  ns=$(kp get ns -l "openchoreo.dev/namespace=default,openchoreo.dev/project=default,openchoreo.dev/environment=$e" \
    -o jsonpath='{.items[0].metadata.name}')
  [ -n "$ns" ] || { echo "FAIL: no $e data-plane namespace"; exit 1; }
  deadline=$((SECONDS + 120))
  pod=""
  while [ "$SECONDS" -lt "$deadline" ]; do
    pod=$(kp get pod -n "$ns" -l openchoreo.dev/component=dbdemo \
      --field-selector=status.phase=Running -o name 2>/dev/null | head -1 | cut -d/ -f2 || true)
    [ -n "$pod" ] && break
    sleep 5
  done
  [ -n "$pod" ] || { echo "FAIL: no Running dbdemo pod in $ns within 120s"; exit 1; }
  out=$(select1 "$ns" "$pod")
  [ "$out" = "1" ] || { echo "FAIL: $e SELECT 1 printed '$out'"; exit 1; }
  echo "ok: $e SELECT 1 from $ns/$pod prints 1"

  pvc=$(kp get pvc -n "$ns" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.phase}{"\n"}{end}' \
    | grep -E "^data-r-dbdemo-postgres-$e-[a-z0-9]+-0 " || true)
  case "$pvc" in
    *" Bound") echo "ok: $e PVC ${pvc% *} Bound" ;;
    *) echo "FAIL: $e PVC not Bound (got '${pvc:-none}')"; exit 1 ;;
  esac
done

# 6. Production survives a Postgres pod restart (on its own data plane).
PK="$PRODPK"
ns=$(kp get ns -l openchoreo.dev/namespace=default,openchoreo.dev/project=default,openchoreo.dev/environment=production \
  -o jsonpath='{.items[0].metadata.name}')
pod=$(kp get pod -n "$ns" -l openchoreo.dev/component=dbdemo \
  --field-selector=status.phase=Running -o name | head -1 | cut -d/ -f2)
select1 "$ns" "$pod" "CREATE TABLE IF NOT EXISTS d29_probe(k text PRIMARY KEY); INSERT INTO d29_probe VALUES ('kept') ON CONFLICT DO NOTHING;" >/dev/null 2>&1
sts=$(kp get statefulset -n "$ns" -o name | grep -E 'r-dbdemo-postgres-production' | head -1 | cut -d/ -f2)
[ -n "$sts" ] || { echo "FAIL: no production Postgres StatefulSet in $ns"; exit 1; }
kp delete pod -n "$ns" "$sts-0" --wait=true >/dev/null
# Wait for the StatefulSet to be 1/1 again, then read the table (retry: the
# status can lag the delete by a moment).
deadline=$((SECONDS + 180))
kept=""; ready=""
while [ "$SECONDS" -lt "$deadline" ]; do
  ready=$(kp get statefulset "$sts" -n "$ns" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
  if [ "$ready" = "1" ]; then
    kept=$(select1 "$ns" "$pod" "SELECT k FROM d29_probe" 2>/dev/null || true)
    [ -n "$kept" ] && break
  fi
  sleep 5
done
[ "$ready" = "1" ] || { echo "FAIL: $sts not 1/1 Ready within 180s after pod delete"; exit 1; }
[ "$kept" = "kept" ] || { echo "FAIL: d29_probe lost after restart (got '$kept')"; exit 1; }
echo "ok: production table survived a restart of $sts-0"
