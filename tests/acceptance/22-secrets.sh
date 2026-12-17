#!/bin/bash
# A value written to OpenBao reaches the secretdemo pod as DEMO_SECRET through
# SecretReference + secretKeyRef. See docs/learn/secrets.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="SecretReference syncs a secret into the pod env"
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

# 1. Write a fresh value BEFORE anything references it (a missing key would
# leave the pod without its Secret). Dev-mode OpenBao root token: local only.
val="tok-$(date +%s)-$RANDOM"
kubectl exec -n openbao openbao-0 -- sh -c "BAO_TOKEN=root bao kv put secret/demo-secret value='$val'" >/dev/null
echo "ok: value written to secret/demo-secret"

# 2. SecretReference first: the ReleaseBinding reads it at render time.
kubectl apply -f platform/samples/secrets/secretreference.yaml
kubectl apply -f platform/samples/secrets/secretdemo.yaml
kubectl wait releasebinding/secretdemo-development -n default --for=condition=Ready --timeout=180s
echo "ok: secretdemo-development is Ready"

# 3. Find the data-plane namespace and pod.
ns=""
deadline=$((SECONDS + 60))
while [ "$SECONDS" -lt "$deadline" ]; do
  ns=$(kubectl get ns -l openchoreo.dev/namespace=default,openchoreo.dev/project=default,openchoreo.dev/environment=development \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  [ -n "$ns" ] && break
  sleep 3
done
[ -n "$ns" ] || { echo "FAIL: no data-plane namespace for project default / development"; exit 1; }

pod_running() { # prints the name of a Running, non-terminating secretdemo pod
  kubectl get pod -n "$ns" -l openchoreo.dev/component=secretdemo \
    -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' \
    2>/dev/null | awk 'NF==1{print $1; exit}'
}
wait_pod() {
  local p="" deadline=$((SECONDS + 120))
  while [ "$SECONDS" -lt "$deadline" ]; do
    p=$(pod_running)
    [ -n "$p" ] && { echo "$p"; return 0; }
    sleep 3
  done
  return 1
}

# 4. A running pod keeps the env it started with, and a new pod starts with
# whatever the synced Secret holds. So wait until the Secret (refreshed every
# 15s) carries the new value, then recreate the pod.
synced=""
deadline=$((SECONDS + 120))
while [ "$SECONDS" -lt "$deadline" ]; do
  sec=$(kubectl get externalsecret -n "$ns" -l openchoreo.dev/component=secretdemo \
    -o jsonpath='{.items[0].spec.target.name}' 2>/dev/null || true)
  if [ -n "$sec" ]; then
    synced=$(kubectl get secret -n "$ns" "$sec" -o jsonpath='{.data.DEMO_SECRET}' 2>/dev/null | base64 -d 2>/dev/null || true)
    [ "$synced" = "$val" ] && break
  fi
  sleep 3
done
[ "$synced" = "$val" ] || { echo "FAIL: synced Secret did not carry the new value within 120s (is the key in OpenBao and property: value set?)"; exit 1; }
echo "ok: value synced into Secret $sec"
old=$(pod_running || true)
if [ -n "$old" ]; then
  kubectl delete pod -n "$ns" "$old" --wait=true >/dev/null
fi
pod=$(wait_pod) || { echo "FAIL: no Running secretdemo pod in $ns within 120s"; exit 1; }
echo "ok: pod $pod Running"

# 5. Poll until the env var equals the value, byte for byte.
got=""
deadline=$((SECONDS + 120))
while [ "$SECONDS" -lt "$deadline" ]; do
  got=$(kubectl exec -n "$ns" "$pod" -- printenv DEMO_SECRET 2>/dev/null || true)
  [ "$got" = "$val" ] && break
  sleep 5
done
if [ "$got" != "$val" ]; then
  echo "FAIL: DEMO_SECRET in $pod is not the value written (expected $val, got '${got}')"
  exit 1
fi
echo "ok: DEMO_SECRET = $val inside $pod"
