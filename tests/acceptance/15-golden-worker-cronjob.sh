#!/bin/bash
# Golden paths worker + cronjob: the rendered Deployment and CronJob carry our defaults.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="golden paths worker and cronjob render our defaults"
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
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"

cleanup() {
  for c in gp-worker gp-cron; do
    kubectl delete component "$c" -n default --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
    kubectl delete workload "$c-workload" -n default --ignore-not-found >/dev/null 2>&1 || true
  done
}

kubectl apply -f platform/golden-paths/
kubectl apply -f platform/samples/golden-worker/app.yaml
kubectl apply -f platform/samples/golden-cronjob/app.yaml

# worker: Deployment with the golden-path defaults
deadline=$((SECONDS + 180)); ready=""
while [ "$SECONDS" -lt "$deadline" ]; do
  ready=$(kubectl get releasebinding gp-worker-development -n default \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  sleep 5
done
if [ "$ready" != "True" ]; then
  echo "FAIL: gp-worker-development not Ready within 180s"
  kubectl get component gp-worker -n default -o jsonpath='{.status.conditions}' || true
  exit 1
fi
dep=$(kubectl get deploy -A -l "openchoreo.dev/component=gp-worker,openchoreo.dev/environment=development" -o json)
echo "$dep" | jq -e '.items | length == 1' >/dev/null || { echo "FAIL: expected exactly one worker Deployment"; exit 1; }
echo "$dep" | jq -e '.items[0].spec.replicas == 1 and (.items[0].spec.template.spec.containers[0]
  | .resources.limits.cpu == "250m" and .resources.limits.memory == "256Mi"
    and .resources.requests.cpu == "50m" and .resources.requests.memory == "64Mi")' >/dev/null \
  || { echo "FAIL: worker replicas/limits/requests are not the golden-path defaults"; exit 1; }

# cronjob: poll for the CronJob object (a CronJob-only release may never report Ready)
deadline=$((SECONDS + 120)); cj=""
while [ "$SECONDS" -lt "$deadline" ]; do
  cj=$(kubectl get cronjob -A -l "openchoreo.dev/component=gp-cron" -o json 2>/dev/null || true)
  [ -n "$cj" ] && echo "$cj" | jq -e '.items | length == 1' >/dev/null 2>&1 && break
  sleep 5
done
echo "$cj" | jq -e '.items | length == 1' >/dev/null 2>&1 || { echo "FAIL: no CronJob for gp-cron within 120s"; exit 1; }
echo "$cj" | jq -e '.items[0].spec
  | .schedule == "0 3 * * *" and .concurrencyPolicy == "Forbid"
    and .successfulJobsHistoryLimit == 3 and .failedJobsHistoryLimit == 1
    and .jobTemplate.spec.backoffLimit == 2 and .jobTemplate.spec.activeDeadlineSeconds == 600
    and .jobTemplate.spec.template.spec.restartPolicy == "OnFailure"
    and (.jobTemplate.spec.template.spec.containers[0]
      | .resources.limits.cpu == "250m" and .resources.limits.memory == "256Mi"
        and .resources.requests.cpu == "50m" and .resources.requests.memory == "64Mi")' >/dev/null \
  || { echo "FAIL: CronJob does not carry the golden-path defaults"; exit 1; }
echo "ok: worker and cronjob golden paths render the defaults"
