#!/bin/bash
# migrate-workload.sh carries migdemo's SecretReference to the target and
# refuses --cutover while migdemo-caller depends on it. See docs/learn/migration.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
WHAT="migrate-workload.sh carries the secret and refuses to strand a dependant"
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
cleanup() {
  for ns in default migdemo-target; do
    kubectl delete component migdemo-caller migdemo -n "$ns" --ignore-not-found --wait=true --timeout=120s
    kubectl delete workload migdemo-caller-workload migdemo-workload -n "$ns" --ignore-not-found
    kubectl delete secretreference migdemo-secret -n "$ns" --ignore-not-found
  done
  scripts/new-namespace.sh migdemo-target --delete
  kubectl exec -n openbao openbao-0 -- sh -c "BAO_TOKEN=root bao kv metadata delete secret/migdemo-secret" >/dev/null
}

command -v kubectl >/dev/null || { echo "FAIL: kubectl required"; exit 1; }
fail() { echo "FAIL: $*"; exit 1; }

# 1. Value first: a missing key leaves the pod without its Secret.
val="tok-$(date +%s)-$RANDOM"
kubectl exec -n openbao openbao-0 -- sh -c "BAO_TOKEN=root bao kv put secret/migdemo-secret value='$val'" >/dev/null
echo "ok: value written to secret/migdemo-secret"

# 2. Target namespace, then the source: SecretReference, migdemo, a caller.
scripts/new-namespace.sh migdemo-target
kubectl apply -f platform/samples/migration/secretreference.yaml
kubectl apply -f platform/samples/migration/migdemo.yaml
kubectl wait releasebinding/migdemo-development -n default --for=create --timeout=60s
kubectl wait releasebinding/migdemo-development -n default --for=condition=Ready --timeout=180s
kubectl apply -f platform/samples/migration/caller.yaml
kubectl wait releasebinding/migdemo-caller-development -n default --for=condition=Ready --timeout=180s
echo "ok: migdemo and migdemo-caller are Ready in default"

# 3. A dependant blocks --cutover, and nothing has been copied.
rc=0
out=$(scripts/migrate-workload.sh migdemo default migdemo-target --cutover 2>&1) || rc=$?
echo "$out"
[ "$rc" -ne 0 ] || fail "--cutover succeeded with a dependant"
grep -q migdemo-caller <<<"$out" || fail "refusal does not name migdemo-caller"
kubectl get component migdemo -n default >/dev/null || fail "refused run removed migdemo from default"
! kubectl get component migdemo -n migdemo-target >/dev/null 2>&1 || fail "refused run copied migdemo"
echo "ok: --cutover refused and names migdemo-caller"

# 4. --force goes through; the SecretReference arrives before the Workload.
scripts/migrate-workload.sh migdemo default migdemo-target --cutover --force
kubectl get secretreference migdemo-secret -n migdemo-target >/dev/null || fail "SecretReference not copied"
echo "ok: SecretReference copied to migdemo-target"

# 5. The value reaches the pod. Force-sync the ExternalSecret if it lags.
ns=$(kubectl get ns -l openchoreo.dev/namespace=migdemo-target,openchoreo.dev/project=default,openchoreo.dev/environment=development \
  -o jsonpath='{.items[0].metadata.name}')
[ -n "$ns" ] || fail "no data-plane namespace for migdemo-target"
got="" synced=0
deadline=$((SECONDS + 150))
while [ "$SECONDS" -lt "$deadline" ]; do
  pod=$(kubectl get pod -n "$ns" -l openchoreo.dev/component=migdemo \
    -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null | awk 'NF==1{print $1; exit}')
  if [ -n "$pod" ]; then
    got=$(kubectl exec -n "$ns" "$pod" -- printenv MIGDEMO_TOKEN 2>/dev/null || true)
    [ "$got" = "$val" ] && break
  fi
  if [ "$synced" = 0 ] && [ "$SECONDS" -gt $((deadline - 120)) ]; then
    for es in $(kubectl get externalsecret -n "$ns" -o name); do
      kubectl annotate "$es" -n "$ns" force-sync="$(date +%s)" --overwrite >/dev/null || true
    done
    synced=1
  fi
  sleep 5
done
[ "$got" = "$val" ] || fail "MIGDEMO_TOKEN in $ns is '$got', want '$val'"
echo "ok: MIGDEMO_TOKEN = $val inside $pod"
! kubectl get component migdemo -n default >/dev/null 2>&1 || fail "migdemo still in default"
echo "ok: migdemo gone from default"

# 6. Informational: what the stranded caller looks like (not asserted).
sleep 20
echo "info: migdemo-caller-development Ready=$(kubectl get releasebinding migdemo-caller-development -n default -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}/{.status.conditions[?(@.type=="Ready")].reason}: {.status.conditions[?(@.type=="Ready")].message}' 2>&1)"
