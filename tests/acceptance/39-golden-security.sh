#!/bin/bash
# Golden paths are secure by default: Deployment and CronJob carry the baseline and still run.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

WHAT="golden paths render the security baseline and still run"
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
command -v curl >/dev/null || { echo "FAIL: curl required"; exit 1; }
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"

cleanup() {
  for c in gp-http gp-cron; do
    kubectl delete component "$c" -n default --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
    kubectl delete workload "$c-workload" -n default --ignore-not-found >/dev/null 2>&1 || true
  done
}

kubectl apply -f platform/golden-paths/
kubectl apply -f platform/samples/golden-http/app.yaml -f platform/samples/golden-cronjob/app.yaml

# A CronJob-only release may never report Ready, so only gp-http is awaited.
deadline=$((SECONDS + 180)); ready=""
while [ "$SECONDS" -lt "$deadline" ]; do
  ready=$(kubectl get releasebinding gp-http-development -n default \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  sleep 5
done
[ "$ready" = "True" ] || { echo "FAIL: gp-http-development not Ready within 180s"; exit 1; }

# <pod spec path> <container spec path> checks, same fields for both kinds.
baseline='(.automountServiceAccountToken == false
  and .securityContext.runAsNonRoot == true
  and .securityContext.seccompProfile.type == "RuntimeDefault"
  and (.containers[0].securityContext
    | .allowPrivilegeEscalation == false and .readOnlyRootFilesystem == true
      and .capabilities.drop == ["ALL"])
  and ([.volumes[]? | select(.name == "tmp" and .emptyDir != null)] | length == 1)
  and ([.containers[0].volumeMounts[]? | select(.name == "tmp" and .mountPath == "/tmp")] | length == 1))'

dep=$(kubectl get deploy -A -l "openchoreo.dev/component=gp-http,openchoreo.dev/environment=development" -o json)
echo "$dep" | jq -e '.items | length == 1' >/dev/null || { echo "FAIL: expected exactly one Deployment"; exit 1; }
echo "$dep" | jq -e ".items[0].spec.template.spec | $baseline" >/dev/null \
  || { echo "FAIL: Deployment lacks the baseline"; echo "$dep" | jq '.items[0].spec.template.spec'; exit 1; }
echo "ok: Deployment carries the baseline"

deadline=$((SECONDS + 120)); cj=""
while [ "$SECONDS" -lt "$deadline" ]; do
  cj=$(kubectl get cronjob -A -l "openchoreo.dev/component=gp-cron" -o json 2>/dev/null || true)
  [ -n "$cj" ] && echo "$cj" | jq -e '.items | length == 1' >/dev/null 2>&1 && break
  sleep 5
done
echo "$cj" | jq -e '.items | length == 1' >/dev/null 2>&1 || { echo "FAIL: no CronJob for gp-cron within 120s"; exit 1; }
echo "$cj" | jq -e ".items[0].spec.jobTemplate.spec.template.spec | $baseline" >/dev/null \
  || { echo "FAIL: CronJob lacks the baseline"; echo "$cj" | jq '.items[0].spec.jobTemplate.spec.template.spec'; exit 1; }
echo "ok: CronJob carries the baseline"

# Run one Job now instead of waiting for the 03:00 schedule: it must start as non-root and complete.
cj_ns=$(echo "$cj" | jq -r '.items[0].metadata.namespace'); cj_name=$(echo "$cj" | jq -r '.items[0].metadata.name')
JOB="gp-cron-now-$$"
kubectl create job "$JOB" -n "$cj_ns" --from="cronjob/$cj_name" >/dev/null
trap 'rc=$?; kubectl delete job "$JOB" -n "$cj_ns" --ignore-not-found --wait=true >/dev/null 2>&1; cleanup 2>/dev/null || true; acc_finish "$rc"' EXIT
kubectl wait job "$JOB" -n "$cj_ns" --for=condition=Complete --timeout=90s >/dev/null \
  || { echo "FAIL: hardened CronJob's Job did not complete"; kubectl get pods -n "$cj_ns" -l job-name="$JOB" -o wide; exit 1; }
echo "ok: CronJob's Job runs as non-root and completes"

# The hardened pod must be Running and answer through the gateway.
ns=$(echo "$dep" | jq -r '.items[0].metadata.namespace')
deadline=$((SECONDS + 120)); phase=""
while [ "$SECONDS" -lt "$deadline" ]; do
  phase=$(kubectl get pod -n "$ns" -l "openchoreo.dev/component=gp-http" \
    -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)
  [ "$phase" = "Running" ] && break
  sleep 5
done
[ "$phase" = "Running" ] || { echo "FAIL: gp-http pod is '$phase', not Running"; kubectl get pod -n "$ns" -l "openchoreo.dev/component=gp-http" || true; exit 1; }

gw="$(app_url development default)/gp-http-http/greeter/greet"
body=""; deadline=$((SECONDS + 60))
while [ "$SECONDS" -lt "$deadline" ]; do
  body=$(curl -sf -m 5 "$gw" 2>/dev/null || true)
  [ "$body" = "Hello, Stranger!" ] && break
  sleep 3
done
[ "$body" = "Hello, Stranger!" ] || { echo "FAIL: endpoint answered '$body', expected 'Hello, Stranger!'"; exit 1; }
echo "ok: hardened gp-http runs and answers"
