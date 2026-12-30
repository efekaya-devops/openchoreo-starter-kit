#!/bin/bash
# Move a stateless workload to another OpenChoreo namespace on the same
# environment. The source is untouched until the copy answers. See docs/learn/migration.md.
# Usage: migrate-workload.sh <component> <from-ns> <to-ns> [--env development] [--cutover [--force]]
set -euo pipefail

usage() { echo "usage: $0 <component> <from-ns> <to-ns> [--env development] [--cutover [--force]]" >&2; exit 2; }

env=development cutover=0 force=0 pos=()
while [ $# -gt 0 ]; do
  case "$1" in
    --env) [ $# -ge 2 ] || usage; env=$2; shift 2 ;;
    --cutover) cutover=1; shift ;;
    --force) force=1; shift ;;
    -*) usage ;;
    *) pos+=("$1"); shift ;;
  esac
done
[ "${#pos[@]}" -eq 3 ] || usage
c=${pos[0]} from=${pos[1]} to=${pos[2]}

die() { echo "FAIL: $*" >&2; exit 1; }
dns='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
for v in "$c" "$from" "$to" "$env"; do
  [[ "$v" =~ $dns ]] || die "'$v' is not a DNS label"
done
[ "$from" != "$to" ] || die "source and target namespace are the same"
command -v jq >/dev/null || die "jq required"

# --- preflight: nothing changes until all of it passes
[ "$(kubectl get ns "$to" -o jsonpath='{.metadata.labels.openchoreo\.dev/control-plane}' 2>/dev/null)" = true ] \
  || die "namespace $to is missing or lacks label openchoreo.dev/control-plane=true"
ready() { kubectl get "$1" -n "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }
[ "$(ready environment/"$env" "$to")" = True ] || die "Environment $env is not Ready in $to"
kubectl get component "$c" -n "$from" >/dev/null 2>&1 || die "component $c not found in $from"
project=$(kubectl get component "$c" -n "$from" -o jsonpath='{.spec.owner.projectName}')
kubectl get project "$project" -n "$to" >/dev/null 2>&1 || die "project $project not found in $to"
[ "$(ready projectreleasebinding/"$project-$env" "$to")" = True ] \
  || die "ProjectReleaseBinding $project-$env is not Ready in $to"
! kubectl get component "$c" -n "$to" >/dev/null 2>&1 || die "component $c already exists in $to"

# Workloads carry no component label here, so match on spec.owner.componentName.
workloads=$(kubectl get workload -n "$from" -o json | jq -c --arg c "$c" '[.items[]|select(.spec.owner.componentName==$c)]')
[ "$(jq length <<<"$workloads")" -eq 1 ] || die "expected exactly one Workload for $c in $from"

# SecretReferences the Workload names (env and files); a missing one in the source stops us.
secrets=$(jq -r '[.[0].spec.container | ((.env // [])[], (.files // [])[]) | .valueFrom.secretKeyRef.name? // empty] | unique[]' <<<"$workloads")
for s in $secrets; do
  kubectl get secretreference "$s" -n "$from" >/dev/null 2>&1 || die "SecretReference $s (used by $c) not found in $from"
done

# Same-namespace callers break when $c leaves; a dependency has no namespace field (docs/learn/migration.md).
dependants=$(kubectl get workload -n "$from" -o json | jq -r --arg c "$c" \
  '.items[]|select(any(.spec.dependencies.endpoints[]?; .component==$c))|"  \(.spec.owner.componentName) (workload \(.metadata.name))"')
if [ -n "$dependants" ]; then
  echo "dependants in $from that call $c:" >&2
  echo "$dependants" >&2
  if [ "$cutover" = 1 ] && [ "$force" = 0 ]; then
    die "refusing --cutover while dependants exist; move them too, switch them to the external URL, or add --force"
  fi
  echo "WARN: after --cutover these lose their dependency target" >&2
fi

copied=()
rollback() {
  echo "FAIL: $1; removing the copy in $to, source $from untouched" >&2
  for s in ${copied[@]+"${copied[@]}"}; do kubectl delete secretreference "$s" -n "$to" --ignore-not-found >/dev/null || true; done
  kubectl delete component "$c" -n "$to" --ignore-not-found --wait=true --timeout=120s >/dev/null || true
  kubectl get workload -n "$to" -o json | jq -r --arg c "$c" '.items[]|select(.spec.owner.componentName==$c)|.metadata.name' \
    | xargs -r -I{} kubectl delete workload {} -n "$to" --ignore-not-found >/dev/null || true
  exit 1
}

# --- copy: SecretReferences, then Component, then Workload
strip='{apiVersion, kind, metadata: {name: .metadata.name, namespace: $to,
  labels: .metadata.labels, annotations: (.metadata.annotations // {} | del(.["kubectl.kubernetes.io/last-applied-configuration"]))}, spec}
  | del(.. | nulls)'
for s in $secrets; do
  if kubectl get secretreference "$s" -n "$to" >/dev/null 2>&1; then
    echo "skip: SecretReference $s already exists in $to"
  else
    kubectl get secretreference "$s" -n "$from" -o json | jq --arg to "$to" "$strip" | kubectl apply -f - || rollback "copying SecretReference $s failed"
    copied+=("$s"); echo "copied SecretReference $s"
  fi
done
{
  kubectl get component "$c" -n "$from" -o json | jq --arg to "$to" "$strip" | kubectl apply -f -
  jq '.[0]' <<<"$workloads" | jq --arg to "$to" "$strip" | kubectl apply -f -
} || rollback "copy failed"

# --- verify
# The controller creates the binding after the apply; wait on a missing object fails at once.
kubectl wait releasebinding/"$c-$env" -n "$to" --for=create --timeout=60s >/dev/null 2>&1 \
  || rollback "releasebinding $c-$env was not created in $to within 60 s"
kubectl wait releasebinding/"$c-$env" -n "$to" --for=condition=Ready --timeout=180s >/dev/null 2>&1 \
  || rollback "releasebinding $c-$env not Ready in $to within 180 s"
eps=$(kubectl get releasebinding "$c-$env" -n "$to" -o json | jq -c '.status.endpoints // []')
urls=$(jq -r '.[]|select(.externalURLs.http)|.externalURLs.http|"\(.scheme)://\(.host):\(.port)\(.path)"' <<<"$eps")
for u in $urls; do
  deadline=$((SECONDS + 60)) ok=0
  while [ "$SECONDS" -lt "$deadline" ]; do
    # An app 404 (no route at the base path) carries x-envoy-upstream-service-time; a gateway miss does not.
    out=$(curl -s -o /dev/null -m 5 -D - -w '%{http_code}' "$u" || true)
    code=${out: -3}
    if [[ "$code" =~ ^[234] ]] && { [ "$code" != 404 ] || grep -qi '^x-envoy-upstream-service-time' <<<"$out"; }; then ok=1; break; fi
    sleep 3
  done
  [ "$ok" = 1 ] || rollback "$u did not answer within 60 s (last code $code)"
  echo "ok: $u answers $code"
done

# --- report
old=$(kubectl get releasebinding "$c-$env" -n "$from" -o json | jq -c '.status.endpoints // []')
show() { jq -r --arg tag "$2" '.[]|"\($tag) \(.name): external \(.externalURLs.http // empty|"\(.scheme)://\(.host):\(.port)\(.path)")  in-cluster \(.serviceURL|"\(.host):\(.port)")"' <<<"$1"; }
show "$old" "old"
show "$eps" "new"

if [ "$cutover" = 0 ]; then
  echo "no --cutover: $c runs in both $from and $to; rerun with --cutover to remove the source"
  exit 0
fi

# --- cutover
others=$(kubectl get releasebinding -n "$from" -o json | jq -r --arg c "$c" --arg e "$env" \
  '[.items[]|select(.spec.owner.componentName==$c and .spec.environment!=$e)]|length')
if [ "$others" = 0 ]; then
  dp=$(kubectl get ns -l "openchoreo.dev/namespace=$from,openchoreo.dev/project=$project,openchoreo.dev/environment=$env" -o jsonpath='{.items[0].metadata.name}')
  kubectl delete component "$c" -n "$from" --wait=true --timeout=180s
  kubectl get workload -n "$from" -o json | jq -r --arg c "$c" '.items[]|select(.spec.owner.componentName==$c)|.metadata.name' \
    | xargs -r -I{} kubectl delete workload {} -n "$from" --ignore-not-found
  deadline=$((SECONDS + 120))
  while [ -n "$(kubectl get pods -n "$dp" -l "openchoreo.dev/component=$c" -o name)" ]; do
    [ "$SECONDS" -lt "$deadline" ] || die "pods of $c still running in $dp after 120 s"
    sleep 3
  done
  echo "cutover: $c removed from $from"
else
  kubectl delete releasebinding "$c-$env" -n "$from" --wait=true --timeout=120s
  sleep 30
  if kubectl get releasebinding "$c-$env" -n "$from" >/dev/null 2>&1; then
    echo "binding $c-$env was recreated in $from; setting autoDeploy=false and deleting it again" >&2
    kubectl patch component "$c" -n "$from" --type merge -p '{"spec":{"autoDeploy":false}}'
    kubectl delete releasebinding "$c-$env" -n "$from" --wait=true --timeout=120s
  fi
  echo "cutover: $c-$env removed from $from; other environments untouched"
fi
