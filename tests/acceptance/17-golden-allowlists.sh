#!/bin/bash
# Golden path allowlists: only dockerfile-builder, only listed traits.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."
command -v kubectl >/dev/null || { echo "FAIL: kubectl required"; exit 1; }
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="golden path allowlists enforce workflows and traits"
acc_finish() {
  local rc="$1"
  if [ "$rc" -eq 0 ]; then
    [ "${ACC_CHILD:-0}" = "1" ] || echo "[PASS] $WHAT"
  else
    echo "[FAIL] $WHAT"
  fi
  exit "$rc"
}

COMPONENTS="gp-deny-wf gp-ok-wf gp-deny-trait gp-ok-trait"
cleanup() {
  for c in $COMPONENTS; do
    kubectl delete component "$c" -n default --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
    kubectl delete workload "$c-workload" -n default --ignore-not-found >/dev/null 2>&1 || true
  done
}
trap 'rc=$?; cleanup 2>/dev/null || true; acc_finish "$rc"' EXIT

kubectl apply -f platform/golden-paths/

for t in http-service worker cronjob web-frontend; do
  kubectl get componenttype "$t" -n default -o json | jq -e '.spec.allowedWorkflows == [{"kind":"ClusterWorkflow","name":"dockerfile-builder"}]' >/dev/null \
    || { echo "FAIL: componenttype/$t must allow only dockerfile-builder"; exit 1; }
done
echo "ok: all golden paths allow only dockerfile-builder"

ready_field() { # component, field (reason|status|message)
  kubectl get component "$1" -n default -o jsonpath="{.status.conditions[?(@.type==\"Ready\")].$2}" 2>/dev/null || true
}
wait_reason() { # component, expected reason, expected status
  local i
  for i in $(seq 1 24); do
    if [ "$(ready_field "$1" reason)" = "$2" ] && [ "$(ready_field "$1" status)" = "$3" ]; then
      echo "ok: $1 Ready=$3 reason=$2"; return 0
    fi
    sleep 5
  done
  echo "FAIL: $1 has reason '$(ready_field "$1" reason)' status '$(ready_field "$1" status)', expected $2/$3"
  kubectl get component "$1" -n default -o jsonpath='{.status.conditions}' || true
  exit 1
}

workload() { # component
cat <<EOF
apiVersion: openchoreo.dev/v1alpha1
kind: Workload
metadata: {name: $1-workload, namespace: default}
spec:
  owner: {componentName: $1, projectName: default}
  container:
    image: "ghcr.io/openchoreo/samples/greeter-service:latest"
    command: [./go-greeter]
    args: [--port, "9090"]
EOF
}

# 1. paketo is not allowed (no Workload needed: the workflow check runs first)
kubectl apply -f - <<'EOF'
apiVersion: openchoreo.dev/v1alpha1
kind: Component
metadata: {name: gp-deny-wf, namespace: default}
spec:
  owner: {projectName: default}
  autoDeploy: false
  componentType: {kind: ComponentType, name: deployment/http-service}
  workflow:
    kind: ClusterWorkflow
    name: paketo-buildpacks-builder
    parameters:
      repository:
        url: "https://github.com/openchoreo/sample-workloads"
        revision: {branch: main}
        appPath: "/service-go-greeter"
EOF
wait_reason gp-deny-wf WorkflowNotAllowed False

# 2. dockerfile-builder passes the workflow check (stops later, at the missing Workload)
kubectl apply -f - <<'EOF'
apiVersion: openchoreo.dev/v1alpha1
kind: Component
metadata: {name: gp-ok-wf, namespace: default}
spec:
  owner: {projectName: default}
  autoDeploy: false
  componentType: {kind: ComponentType, name: deployment/http-service}
  workflow:
    kind: ClusterWorkflow
    name: dockerfile-builder
    parameters:
      repository:
        url: "https://github.com/openchoreo/sample-workloads"
        revision: {branch: main}
        appPath: "/service-go-greeter"
      docker:
        context: "/service-go-greeter"
        filePath: "/service-go-greeter/Dockerfile"
EOF
wait_reason gp-ok-wf WorkloadNotFound False

# 3. a trait that is not in allowedTraits
kubectl apply -f - <<'EOF'
apiVersion: openchoreo.dev/v1alpha1
kind: Component
metadata: {name: gp-deny-trait, namespace: default}
spec:
  owner: {projectName: default}
  autoDeploy: false
  componentType: {kind: ComponentType, name: deployment/http-service}
  traits:
    - {kind: ClusterTrait, name: persistent-volume-claim, instanceName: data}
EOF
workload gp-deny-trait | kubectl apply -f -
wait_reason gp-deny-trait InvalidConfiguration False
case "$(ready_field gp-deny-trait message)" in
  *"not in the allowed list"*) echo "ok: message names the allowed list" ;;
  *) echo "FAIL: unexpected message: $(ready_field gp-deny-trait message)"; exit 1 ;;
esac

# 4. an allowed trait passes validation
kubectl apply -f - <<'EOF'
apiVersion: openchoreo.dev/v1alpha1
kind: Component
metadata: {name: gp-ok-trait, namespace: default}
spec:
  owner: {projectName: default}
  autoDeploy: false
  componentType: {kind: ComponentType, name: deployment/http-service}
  traits:
    - {kind: ClusterTrait, name: observability-alert-rule, instanceName: alerts}
EOF
workload gp-ok-trait | kubectl apply -f -
wait_reason gp-ok-trait Reconciled True
echo "ok: allowlists enforced"
