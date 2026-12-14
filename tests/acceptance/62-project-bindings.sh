#!/bin/bash
# a Project gets a ProjectReleaseBinding for every environment of its
# pipeline within 150 s, and they go with the Project. Also in a namespace made
# by scripts/new-namespace.sh. See docs/learn/project-bindings.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
WHAT="projects get bindings for every environment automatically and lose them on delete"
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
nsx=pbdemo-ns
cleanup() {
  kubectl delete project pbdemo -n default --ignore-not-found --wait=true --timeout=120s
  kubectl delete projectreleasebinding pbghost-development -n default --ignore-not-found --wait=false
  scripts/new-namespace.sh "$nsx" --delete
}

command -v kubectl >/dev/null || { echo "FAIL: kubectl required"; exit 1; }
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
kubectl get cronjob project-binding-reconciler -n openchoreo-control-plane >/dev/null \
  || { echo "FAIL: reconciler CronJob missing (make platform)"; exit 1; }

PRB=projectreleasebindings.openchoreo.dev
# ready <ns> <project>: number of Ready bindings of the project.
ready() {
  kubectl get "$PRB" -n "$1" -l "openchoreo.dev/project=$2" -o json \
    | jq '[.items[] | select(.status.conditions[]? | .type == "Ready" and .status == "True")] | length'
}
# count <ns> <project>: number of bindings of the project, Ready or not.
count() { kubectl get "$PRB" -n "$1" -l "openchoreo.dev/project=$2" -o name | wc -l | tr -d ' '; }
# until_ok <seconds> <shell snippet>: re-evaluate the snippet every 3 s.
until_ok() {
  local d=$((SECONDS + $1)); shift
  until eval "$*"; do [ "$SECONDS" -lt "$d" ] || return 1; sleep 3; done
}
project() {
  kubectl apply -f - <<YAML
apiVersion: openchoreo.dev/v1alpha1
kind: Project
metadata: {name: $2, namespace: $1}
spec: {deploymentPipelineRef: {kind: DeploymentPipeline, name: default}, type: {kind: ClusterProjectType, name: default}}
YAML
}

# a. Project without bindings: all three environments get one, Ready.
project default pbdemo
t=$SECONDS
until_ok 150 '[ "$(ready default pbdemo)" = 3 ]' || { echo "FAIL: pbdemo has $(ready default pbdemo)/3 Ready bindings after 150 s"; exit 1; }
echo "ok: development, staging, production bindings Ready after $((SECONDS - t)) s"
envs=$(kubectl get "$PRB" -n default -l openchoreo.dev/project=pbdemo -o jsonpath='{range .items[*]}{.spec.environment} {end}' | tr ' ' '\n' | sort | tr '\n' ' ')
[ "$envs" = "development production staging " ] || { echo "FAIL: environments '$envs'"; exit 1; }

# b. The production data-plane namespace is on the prod cluster.
prod=$HOME/.kube/k3d-openchoreo-prod.yaml
dpprod=$(kubectl get "$PRB" pbdemo-production -n default -o jsonpath='{.status.namespace}')
dpdev=$(kubectl get "$PRB" pbdemo-development -n default -o jsonpath='{.status.namespace}')
if [ -f "$prod" ]; then
  kubectl --kubeconfig "$prod" get ns "$dpprod" >/dev/null || { echo "FAIL: $dpprod missing on the prod cluster"; exit 1; }
  echo "ok: $dpprod exists on the prod cluster"
else
  echo "skip: no $prod, prod namespace not checked"
fi
kubectl get ns "$dpdev" >/dev/null || { echo "FAIL: $dpdev missing"; exit 1; }

# c. Deleting the Project removes its bindings (and the data-plane namespaces).
kubectl delete project pbdemo -n default --wait=true --timeout=150s
t=$SECONDS
until_ok 150 '[ "$(count default pbdemo)" = 0 ]' || { echo "FAIL: pbdemo bindings still exist after 150 s"; exit 1; }
echo "ok: bindings gone $((SECONDS - t)) s after the Project delete returned"
until_ok 60 '! kubectl get ns "$dpdev" >/dev/null 2>&1' || { echo "FAIL: $dpdev still exists"; exit 1; }
if [ -f "$prod" ]; then
  until_ok 60 '! kubectl --kubeconfig "$prod" get ns "$dpprod" >/dev/null 2>&1' || { echo "FAIL: $dpprod still exists on prod"; exit 1; }
fi
echo "ok: data-plane namespaces gone"

# d. A binding whose Project does not exist is deleted by the reconciler.
kubectl apply -f - <<'YAML'
apiVersion: openchoreo.dev/v1alpha1
kind: ProjectReleaseBinding
metadata: {name: pbghost-development, namespace: default, labels: {openchoreo.dev/project: pbghost, openchoreo.dev/environment: development}}
spec: {owner: {projectName: pbghost}, environment: development}
YAML
t=$SECONDS
until_ok 150 '[ "$(count default pbghost)" = 0 ]' || { echo "FAIL: orphan binding still exists after 150 s"; exit 1; }
echo "ok: orphan binding deleted after $((SECONDS - t)) s"

# e. A namespace from new-namespace.sh (pipeline with development only).
scripts/new-namespace.sh "$nsx" >/dev/null
project "$nsx" pbdemo2
until_ok 150 '[ "$(ready "$nsx" pbdemo2)" = 1 ]' || { echo "FAIL: no Ready development binding for pbdemo2 in $nsx"; exit 1; }
[ "$(count "$nsx" pbdemo2)" = 1 ] || { echo "FAIL: pbdemo2 has bindings beyond development"; exit 1; }
echo "ok: $nsx pbdemo2-development Ready, no other environments"
