#!/bin/bash
# Build a container image on OpenRiti: apply the sample
# WorkflowRun (Component `built` + WorkflowRun `built-build-01` from
# platform/buildpacks-workflowrun.yaml) against ClusterWorkflow/
# dockerfile-builder, poll until the WorkflowRun reports Succeeded, and
# prove a container image was produced: the platform-generated Workload
# `built-workload` must carry an image from the local registry
# (host.k3d.internal:10082/...). See docs/learn/workflow-runs.md.
#
# WorkflowRun status shape (measured): conditions of type WorkflowCompleted
# (False/WorkflowPending while running), WorkflowRunning, and on success
# WorkflowSucceeded=True. A failure sets reason WorkflowFailed.
#
# Idempotent: if a previous built-build-01 already Succeeded, this only
# re-verifies the image. If a previous run failed, it is deleted first so
# the re-run starts clean and no Error pod is left in workflows-default
# (which would break test 00 on the next `make acceptance`).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="container image built via WorkflowRun"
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

MANIFEST=platform/buildpacks-workflowrun.yaml
RUN=built-build-01
WORKLOAD=built-workload

succeeded() {
  [ "$(kubectl get workflowrun "$RUN" -n default \
      -o jsonpath='{.status.conditions[?(@.type=="WorkflowSucceeded")].status}' 2>/dev/null || true)" = "True" ]
}
# `[]?` and `(.reason // "")` keep this safe while .status/.conditions are
# still absent right after kubectl apply (jq would otherwise error and,
# under pipefail, kill the script).
failed_reason() {
  kubectl get workflowrun "$RUN" -n default \
    -o json | jq -r '[.status.conditions[]? | select((.reason // "") | test("Failed"))][0].reason // ""'
}

# 1. Re-run safety: drop a previous failed run (its Error pod would break
# test 00); keep a previous succeeded run and skip straight to the image
# check.
prev=$(kubectl get workflowrun "$RUN" -n default -o name 2>/dev/null || true)
if [ -n "$prev" ]; then
  if succeeded; then
    echo "ok: workflowrun/$RUN already Succeeded; re-verifying image"
  else
    echo "previous workflowrun/$RUN not Succeeded; deleting it"
    kubectl delete workflowrun "$RUN" -n default --wait=true >/dev/null
    prev=""
  fi
fi

if [ -z "$prev" ]; then
  # 2. Apply the sample WorkflowRun (creates the Component too).
  kubectl apply -f "$MANIFEST"
  # Cold build measured ~7 min (base image pull); warm ~1.5 min.
  echo "waiting for workflowrun/$RUN to build (measured 1.5-7 min)..."
  deadline=$((SECONDS + 600))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if succeeded; then
      break
    fi
    failed=$(failed_reason)
    if [ -n "$failed" ]; then
      echo "FAIL: workflowrun/$RUN reason=$failed"
      kubectl get workflowrun "$RUN" -n default \
        -o json | jq '{conditions: .status.conditions, tasks: [.status.tasks[]? | {name, phase, message}]}' || true
      # Clean up so no Error pod is left in workflows-default for test 00.
      kubectl delete workflowrun "$RUN" -n default >/dev/null || true
      exit 1
    fi
    sleep 10
  done
  if ! succeeded; then
    echo "FAIL: workflowrun/$RUN not Succeeded within 600s"
    kubectl delete workflowrun "$RUN" -n default >/dev/null || true
    exit 1
  fi
  echo "ok: workflowrun/$RUN Succeeded"
  kubectl get workflowrun "$RUN" -n default \
    -o json | jq -c '[.status.tasks[]? | {name, phase}]' || true
fi

# 3. Proof of a build: the platform generated Workload $WORKLOAD for the
# Component and set its image to the local registry.
echo "waiting for workload/$WORKLOAD image..."
deadline=$((SECONDS + 180))
image=""
while [ "$SECONDS" -lt "$deadline" ]; do
  image=$(kubectl get workload "$WORKLOAD" -n default \
    -o jsonpath='{.spec.container.image}' 2>/dev/null || true)
  case "$image" in
    "$REGISTRY_HOST"/*) break ;;
  esac
  sleep 5
done
case "$image" in
  "$REGISTRY_HOST"/*)
    echo "ok: $WORKLOAD image=$image"
    ;;
  *)
    echo "FAIL: workload/$WORKLOAD image '${image:-<none>}' is not from the local registry"
    exit 1
    ;;
esac