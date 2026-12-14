#!/usr/bin/env bash
# move Environment `production` from ClusterDataPlane
# `default` to `prod` (the second k3d cluster).
#
# spec.dataPlaneRef is immutable once set (CEL rule "dataPlaneRef is
# immutable once set"), so the Environment cannot be edited in place. The
# move is therefore: delete the production ReleaseBindings, unblock and
# delete the Environment, re-apply platform/base/, wait for Ready.
# Idempotent: a no-op when the Environment already points at `prod`.
# See docs/learn/multi-cluster-promotion.md.
set -euo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"

TMP_PIPELINE=tmp-pipeline

current=$(kubectl get environment production -n default \
  -o jsonpath='{.spec.dataPlaneRef.name}' 2>/dev/null || true)
if [ "$current" = "prod" ]; then
  echo "ok: already on prod"
  exit 0
fi

# Guard before deleting anything: the prod plane must exist and be
# connected, otherwise production would point at a missing plane.
conn=$(kubectl get clusterdataplane prod \
  -o jsonpath='{.status.agentConnection.connected}' 2>/dev/null || true)
if [ "$conn" != "true" ]; then
  echo "FAIL: ClusterDataPlane prod is not connected (connected='${conn:-}'); refusing to move production" >&2
  exit 1
fi

# Deleting the Environment also removes the projects' production bindings (the
# install created them, the repo does not have them): remember them for (e).
prb_projects=$(kubectl get projectreleasebinding -n default -o json \
  | jq -r '.items[] | select(.spec.environment == "production") | .spec.owner.projectName')
echo "projects bound to production: ${prb_projects:-none}"

# (a) Delete every ReleaseBinding in namespace default bound to production.
# They carry the finalizer openchoreo.dev/releasebinding-cleanup, which
# removes the rendered resources from the old plane.
echo "listing ReleaseBindings with spec.environment=production..."
bindings=$(kubectl get releasebinding -n default -o json \
  | jq -r '.items[] | select(.spec.environment == "production") | .metadata.name')
if [ -z "$bindings" ]; then
  echo "none"
else
  # shellcheck disable=SC2086  # one name per line, intentionally word-split
  for name in $bindings; do
    echo "deleting releasebinding/$name..."
    kubectl delete releasebinding "$name" -n default --wait=true --timeout=300s || true
  done
  deadline=$((SECONDS + 300))
  # shellcheck disable=SC2086
  for name in $bindings; do
    while [ "$SECONDS" -lt "$deadline" ]; do
      kubectl get releasebinding "$name" -n default >/dev/null 2>&1 || break
      sleep 2
    done
    if kubectl get releasebinding "$name" -n default >/dev/null 2>&1; then
      echo "FAIL: releasebinding/$name still present after 300s (finalizer stuck?)" >&2
      exit 1
    fi
    echo "ok: releasebinding/$name gone"
  done
fi

# (a2) The Environment cannot be deleted while a DeploymentPipeline lists
# it in spec.promotionPaths (the controller answers DeletionBlocked), and
# that pipeline cannot be deleted while Projects reference it. Break the
# point every Project at a throwaway pipeline, delete the pipeline
# that referenced production, wait for it to be gone. Step (c) re-creates
# it from platform/base/; the project refs are restored right after.
repoints=""
echo "checking DeploymentPipeline references to production..."
pipe_refs_prod=$(kubectl get deploymentpipeline -n default -o json \
  | jq -r '[.items[] | select((.spec.promotionPaths // []) | tostring | contains("\"production\"")) | .metadata.name] | join(" ")')
if [ -n "$pipe_refs_prod" ]; then
  echo "pipelines referencing production: $pipe_refs_prod"
  echo "creating throwaway pipeline/$TMP_PIPELINE..."
  kubectl apply -f - <<EOF
apiVersion: openchoreo.dev/v1alpha1
kind: DeploymentPipeline
metadata:
  name: $TMP_PIPELINE
  namespace: default
spec:
  promotionPaths: []
EOF
  projects=$(kubectl get project -n default -o json \
    | jq -r --arg tmp "$TMP_PIPELINE" \
      '.items[] | select(.spec.deploymentPipelineRef.name != null
          and .spec.deploymentPipelineRef.name != $tmp) | .metadata.name')
  # shellcheck disable=SC2086  # one name per line, intentionally word-split
  for p in $projects; do
    echo "repointing project/$p to $TMP_PIPELINE..."
    kubectl patch project "$p" -n default --type=merge \
      -p '{"spec":{"deploymentPipelineRef":{"kind":"DeploymentPipeline","name":"'"$TMP_PIPELINE"'"}}}'
  done
  # Delete each pipeline that referenced production and wait until gone.
  # shellcheck disable=SC2086
  for pipe in $pipe_refs_prod; do
    echo "deleting deploymentpipeline/$pipe..."
    kubectl delete deploymentpipeline "$pipe" -n default --wait=true --timeout=120s || true
    deadline=$((SECONDS + 120))
    while [ "$SECONDS" -lt "$deadline" ]; do
      kubectl get deploymentpipeline "$pipe" -n default >/dev/null 2>&1 || break
      sleep 2
    done
    if kubectl get deploymentpipeline "$pipe" -n default >/dev/null 2>&1; then
      echo "FAIL: deploymentpipeline/$pipe still present after 120s (finalizer stuck?)" >&2
      echo "      not patching finalizers away; check project refs" >&2
      exit 1
    fi
    echo "ok: deploymentpipeline/$pipe gone"
  done
  repoints="yes"
else
  echo "none"
fi

# (b) Delete the Environment itself; the finalizer
# openchoreo.dev/environment-cleanup removes what is left on the old plane.
echo "deleting environment/production..."
kubectl delete environment production -n default --wait=true --timeout=180s || true
deadline=$((SECONDS + 180))
while [ "$SECONDS" -lt "$deadline" ]; do
  kubectl get environment production -n default >/dev/null 2>&1 || break
  sleep 2
done
if kubectl get environment production -n default >/dev/null 2>&1; then
  echo "FAIL: environment/production still present after 180s (finalizer stuck? not patching finalizers)" >&2
  kubectl get environment production -n default \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null || true
  echo >&2
  exit 1
fi
echo "ok: environment/production gone"

# (c) Re-create from platform/base/ with the same flags as `make platform`.
echo "applying platform/base/ (server-side, field-manager app-platform)..."
kubectl apply --server-side --force-conflicts --field-manager=app-platform -f platform/base/

# (c2) Restore Project refs and remove the throwaway pipeline.
if [ -n "$repoints" ]; then
  projects=$(kubectl get project -n default -o json \
    | jq -r --arg tmp "$TMP_PIPELINE" \
      '.items[] | select(.spec.deploymentPipelineRef.name == $tmp) | .metadata.name')
  # shellcheck disable=SC2086
  for p in $projects; do
    echo "restoring project/$p to pipeline default..."
    kubectl patch project "$p" -n default --type=merge \
      -p '{"spec":{"deploymentPipelineRef":{"kind":"DeploymentPipeline","name":"default"}}}'
  done
  echo "deleting deploymentpipeline/$TMP_PIPELINE..."
  kubectl delete deploymentpipeline "$TMP_PIPELINE" -n default --wait=true --timeout=60s || true
fi

# (d) Wait for the new Environment to be Ready on the prod plane.
echo "waiting for environment/production to be Ready..."
kubectl wait environment/production -n default --for=condition=Ready --timeout=120s
plane=$(kubectl get environment production -n default \
  -o jsonpath='{.spec.dataPlaneRef.name}')
if [ "$plane" != "prod" ]; then
  echo "FAIL: environment/production is on data plane '$plane', want 'prod'" >&2
  exit 1
fi
echo "ok: environment/production is Ready on data plane 'prod'"

# (e) Re-create the projects' production bindings; they create the namespaces on the prod plane.
for p in $prb_projects; do
  kubectl apply -f - <<YAML
apiVersion: openchoreo.dev/v1alpha1
kind: ProjectReleaseBinding
metadata:
  name: $p-production
  namespace: default
  labels: {openchoreo.dev/project: $p, openchoreo.dev/environment: production}
spec:
  owner: {projectName: $p}
  environment: production
  environmentConfigs:
    namespaceLabels:
      pod-security.kubernetes.io/enforce: baseline
      pod-security.kubernetes.io/warn: restricted
      pod-security.kubernetes.io/audit: restricted
YAML
  kubectl wait "projectreleasebinding/$p-production" -n default --for=condition=Ready --timeout=120s
done
echo "ok: production bindings restored for: ${prb_projects:-none}"
