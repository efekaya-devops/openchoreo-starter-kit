#!/bin/bash
# Create or remove an OpenChoreo team namespace. See docs/learn/namespaces.md.
# Usage: new-namespace.sh <name> [--env development] [--project default] [--delete]
set -euo pipefail

usage() { echo "usage: $0 <name> [--env development] [--project default] [--delete]" >&2; exit 2; }

name="" env=development project=default delete=0
while [ $# -gt 0 ]; do
  case "$1" in
    --env) [ $# -ge 2 ] || usage; env=$2; shift 2 ;;
    --project) [ $# -ge 2 ] || usage; project=$2; shift 2 ;;
    --delete) delete=1; shift ;;
    -*) usage ;;
    *) [ -z "$name" ] || usage; name=$1; shift ;;
  esac
done
[ -n "$name" ] || usage

dns='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
for v in "$name" "$env" "$project"; do
  [[ "$v" =~ $dns ]] && [ "${#v}" -le 40 ] || { echo "FAIL: '$v' is not a DNS label of at most 40 chars" >&2; exit 1; }
done
[ "$name" != default ] || { echo "FAIL: refusing to touch namespace 'default'" >&2; exit 1; }

# Wait until the namespace $1 no longer exists (timeout $2 s).
gone() {
  local d=$((SECONDS + $2))
  while kubectl get ns "$1" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$d" ] || { echo "FAIL: namespace $1 still exists after $2 s" >&2; return 1; }
    sleep 3
  done
}

if [ "$delete" = 1 ]; then
  label=$(kubectl get ns "$name" -o jsonpath='{.metadata.labels.openchoreo\.dev/control-plane}' 2>/dev/null || true)
  [ "$label" = true ] || { echo "FAIL: '$name' is missing or lacks label openchoreo.dev/control-plane=true" >&2; exit 1; }
  comps=$(kubectl get component -n "$name" -o name)
  [ -z "$comps" ] || { echo "FAIL: components still in $name, delete them first:" >&2; echo "$comps" >&2; exit 1; }
  dpns=$(kubectl get projectreleasebinding -n "$name" -o jsonpath='{range .items[*]}{.status.namespace}{"\n"}{end}')
  for k in projectreleasebinding project deploymentpipeline environment; do
    kubectl delete "$k" --all -n "$name" --wait=true --timeout=120s
  done
  for d in $dpns; do gone "$d" 120; done
  kubectl delete ns "$name" --wait=true --timeout=120s
  echo "removed namespace $name"
  exit 0
fi

kubectl get environment "$env" -n default >/dev/null 2>&1 || { echo "FAIL: Environment $env not found in namespace default" >&2; exit 1; }
ref_kind=$(kubectl get environment "$env" -n default -o jsonpath='{.spec.dataPlaneRef.kind}')
ref_name=$(kubectl get environment "$env" -n default -o jsonpath='{.spec.dataPlaneRef.name}')

kubectl apply -f - <<YAML
apiVersion: v1
kind: Namespace
metadata: {name: $name, labels: {openchoreo.dev/control-plane: "true"}}
---
apiVersion: openchoreo.dev/v1alpha1
kind: Environment
metadata: {name: $env, namespace: $name}
spec: {dataPlaneRef: {kind: $ref_kind, name: $ref_name}}
---
apiVersion: openchoreo.dev/v1alpha1
kind: DeploymentPipeline
metadata: {name: default, namespace: $name}
spec: {promotionPaths: [{sourceEnvironmentRef: {kind: Environment, name: $env}, targetEnvironmentRefs: []}]}
---
apiVersion: openchoreo.dev/v1alpha1
kind: Project
metadata: {name: $project, namespace: $name}
spec: {deploymentPipelineRef: {kind: DeploymentPipeline, name: default}, type: {kind: ClusterProjectType, name: default}}
---
apiVersion: openchoreo.dev/v1alpha1
kind: ProjectReleaseBinding
metadata:
  name: $project-$env
  namespace: $name
  labels: {openchoreo.dev/project: $project, openchoreo.dev/environment: $env}
spec:
  owner: {projectName: $project}
  environment: $env
  environmentConfigs:
    namespaceLabels:
      pod-security.kubernetes.io/enforce: baseline
      pod-security.kubernetes.io/warn: restricted
      pod-security.kubernetes.io/audit: restricted
YAML

kubectl wait environment/"$env" -n "$name" --for=condition=Ready --timeout=120s
kubectl wait projectreleasebinding/"$project-$env" -n "$name" --for=condition=Ready --timeout=120s
echo "data-plane namespace: $(kubectl get projectreleasebinding "$project-$env" -n "$name" -o jsonpath='{.status.namespace}')"
