#!/usr/bin/env bash
# CI only: measures whether ClusterWorkflow paketo-buildpacks-builder builds the sample on this
# architecture. Prints the result and exits 0 either way; the answer is for docs/learn/workflow-runs.md.
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"
cat <<'Y' | kubectl apply -f - >/dev/null
apiVersion: openchoreo.dev/v1alpha1
kind: Component
metadata:
  name: paketo-probe
  namespace: default
spec:
  owner:
    projectName: default
  componentType:
    kind: ClusterComponentType
    name: deployment/service
  workflow:
    kind: ClusterWorkflow
    name: paketo-buildpacks-builder
    parameters:
      repository:
        url: "https://github.com/openchoreo/sample-workloads"
        revision:
          branch: main
        appPath: "/service-python-reading-list"
---
apiVersion: openchoreo.dev/v1alpha1
kind: WorkflowRun
metadata:
  name: paketo-probe
  namespace: default
  labels:
    openchoreo.dev/project: default
    openchoreo.dev/component: paketo-probe
spec:
  workflow:
    kind: ClusterWorkflow
    name: paketo-buildpacks-builder
    parameters:
      repository:
        url: "https://github.com/openchoreo/sample-workloads"
        revision:
          branch: main
        appPath: "/service-python-reading-list"
Y
start=$SECONDS result=timeout
while [ $((SECONDS - start)) -lt 600 ]; do
  conds=$(kubectl get workflowrun paketo-probe -n default -o jsonpath='{range .status.conditions[*]}{.type}={.status}/{.reason} {end}' 2>/dev/null)
  case "$conds" in
    *WorkflowSucceeded=True*) result=succeeded; break ;;
    *WorkflowFailed*) result=failed; break ;;
  esac
  sleep 10
done
msg="paketo-buildpacks-builder on $(uname -m): $result after $((SECONDS - start))s ($conds)"
echo "$msg"
[ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$msg" >> "$GITHUB_STEP_SUMMARY"
if [ "$result" != succeeded ]; then
  kubectl get workflowrun paketo-probe -n default -o jsonpath='{.status.conditions}{"\n"}'
  kubectl get workflowrun paketo-probe -n default -o jsonpath='{range .status.tasks[*]}{.name}={.phase} {end}{"\n"}'
  for p in $(kubectl get pods -n workflows-default --no-headers 2>/dev/null | awk '/paketo/ {print $1}'); do
    echo "-- logs $p"; kubectl logs -n workflows-default "$p" --all-containers --tail=30 2>&1
  done
fi
kubectl delete workflowrun,component paketo-probe -n default --ignore-not-found >/dev/null 2>&1
kubectl delete pod -n workflows-default -l 'workflows.argoproj.io/workflow' --field-selector=status.phase=Failed --ignore-not-found >/dev/null 2>&1
exit 0
