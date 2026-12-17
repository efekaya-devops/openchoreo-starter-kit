#!/usr/bin/env bash
# Prints the platform manifests to apply: platform/base when the second data plane
# `prod` exists (make up-prod), otherwise the single-data-plane overlay, which runs
# production on ClusterDataPlane default. Used by make platform, make cluster-platform
# and tests 09/10. Usage: scripts/platform-manifests.sh [--context <ctx>]
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
ctx=()
[ "${1:-}" = --context ] && ctx=(--context "$2")
if kubectl "${ctx[@]}" get clusterdataplane prod >/dev/null 2>&1; then
  awk 'FNR==1 && NR>1 {print "---"} {print}' "$root"/platform/base/*.yaml
else
  kubectl kustomize --load-restrictor LoadRestrictionsNone "$root/platform/overlays/single-dataplane"
fi
