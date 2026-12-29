#!/bin/bash
# The workflow plane runs Argo Workflows v4.0.15 or newer. The chart default v4.0.8
# still trusts the compromised eMudhra certificate authorities; the install passes
# --set argo-workflows.images.tag=v4.0.15. Checks every argoproj image in the
# workflow-plane namespace and the controller's --executor-image. Skips when there
# is no workflow plane. ARGO_COMPARE_ONLY=1 runs only the offline version check.
# See docs/learn/workflow-runs.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

WHAT="workflow plane runs Argo Workflows >= 4.0.15"
acc_finish() {
  local rc="$1"
  if [ "$rc" -eq 0 ]; then
    [ "${ACC_CHILD:-0}" = "1" ] || echo "[PASS] $WHAT"
  else
    echo "[FAIL] $WHAT"
  fi
  exit "$rc"
}
trap 'rc=$?; acc_finish "$rc"' EXIT

MIN=4.0.15
# ge <tag>: true when the tag is >= MIN. The leading v is stripped first, because
# sort -V sorts "4.0.15" before every "v..." string and would call v4.0.8 newer.
ge() {
  local v=${1#v}
  [ "$(printf '%s\n%s\n' "$MIN" "$v" | sort -V | head -n1)" = "$MIN" ]
}
for v in v4.0.15 v4.0.16 v4.1.0 v5.0.0 v4.0.100; do ge "$v" || { echo "FAIL: ge $v should pass"; exit 1; }; done
for v in v4.0.8 v4.0.14 v3.9.9 v4.0.9; do ge "$v" && { echo "FAIL: ge $v should fail"; exit 1; }; done
echo "ok: version comparison passes v4.0.15 and newer, fails v4.0.8 and v4.0.14"
[ "${ARGO_COMPARE_ONLY:-0}" = 1 ] && exit 0

command -v kubectl >/dev/null || { echo "FAIL: kubectl required"; exit 1; }
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"
NS=openchoreo-workflow-plane

if ! kc get ns "$NS" >/dev/null 2>&1; then
  WHAT="workflow plane (skipped: no $NS namespace, install with the build add-on)"
  echo "skip: no $NS namespace"
  exit 0
fi

images=$(kc get pods -n "$NS" -o json \
  | jq -r '.items[].spec | (.containers + (.initContainers // []))[].image' | sort -u | grep '/argoproj/' || true)
executor=$(kc get deploy -n "$NS" -o json \
  | jq -r '.items[].spec.template.spec.containers[] | (.args // [])[]' | awk 'p{print;p=0} /^--executor-image(=|$)/{ if (index($0,"=")) print substr($0,index($0,"=")+1); else p=1 }')
[ -n "$images" ] || { echo "FAIL: no argoproj image in $NS"; exit 1; }
[ -n "$executor" ] || { echo "FAIL: no --executor-image argument on a deployment in $NS"; exit 1; }

for img in $images $executor; do
  tag=${img##*:}
  case "$img" in *:*) ;; *) echo "FAIL: $img has no tag"; exit 1 ;; esac
  ge "$tag" || { echo "FAIL: $img is older than v$MIN (see docs/learn/workflow-runs.md)"; exit 1; }
  echo "ok: $img"
done
