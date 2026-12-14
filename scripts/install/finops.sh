#!/bin/bash
# FinOps module (OpenCost + cost adapter) in the observability plane.
# Reuses the plane's Prometheus (no second one). Idempotent. Read docs/learn/cost-insight.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

# Compatibility table: OpenChoreo v1.3.x takes module 0.2.x (community-modules README). Tagged 2026-10-22.
FINOPS_VERSION="0.2.1"
CHART="oci://cr.openchoreo.dev/openchoreo/helm-charts/finops-opencost"
NS=openchoreo-observability-plane

# Explicit kubeconfig: never the default one.
KC="$HOME/.kube/k3d-openchoreo.yaml"
kc() { kubectl --kubeconfig "$KC" --context k3d-openchoreo "$@"; }
avail_mib() { docker exec k3d-openchoreo-server-0 awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo; }

[ -f "$KC" ] || { echo "fail: $KC missing; run make up first" >&2; exit 1; }
kc -n "$NS" get deploy observer >/dev/null 2>&1 \
  || { echo "fail: observability plane missing (WITH_OBSERVABILITY=true)" >&2; exit 1; }
START=$(date +%s)
MEM_BEFORE=$(avail_mib)

echo "==> finops-opencost $FINOPS_VERSION"
helm --kubeconfig "$KC" --kube-context k3d-openchoreo upgrade --install finops-opencost "$CHART" \
  --version "$FINOPS_VERSION" --namespace "$NS" --wait --timeout 5m

kc -n "$NS" rollout status deploy/opencost --timeout=300s
kc -n "$NS" rollout status deploy/finops-opencost-adapter --timeout=300s

echo
echo "finops ok: finops-opencost ${FINOPS_VERSION}, $(($(date +%s) - START)) s,"
echo "MemAvailable ${MEM_BEFORE} MiB before, $(avail_mib) MiB after"
