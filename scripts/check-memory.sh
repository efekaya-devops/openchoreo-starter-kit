#!/bin/bash
# go/no-go memory check for a second k3d cluster on this VM.
#
# Reads VM-wide memory from inside the first k3d container (/proc/meminfo),
# plus per-container docker stats and kubectl top node for context.
#
# Modes and thresholds are decisions, not measurements (see
# docs/learn/multi-cluster.md):
#   before: GO only if MemAvailable >= 2560 MiB
#           (1.8 GiB upper estimate for a second cluster + 0.7 GiB margin)
#   after:  GO only if MemAvailable >= 512 MiB
#           (floor below which the kernel starts killing processes)
# Exit 2 means NO-GO; the caller must not create a cluster in that case.
set -euo pipefail

MODE="${1:-before}"
case "$MODE" in
  before|after) ;;
  *) echo "usage: $0 before|after" >&2; exit 64 ;;
esac

CONTAINER=k3d-openchoreo-server-0
if [ "$MODE" = before ]; then THRESHOLD_MIB=2560; else THRESHOLD_MIB=512; fi

export KUBECONFIG="${KUBECONFIG:-${HOME}/.kube/k3d-openchoreo.yaml}"

if ! docker inspect "$CONTAINER" >/dev/null 2>&1; then
  echo "NO-GO: container $CONTAINER not running; cannot read VM memory" >&2
  exit 2
fi

MEMINFO=$(docker exec "$CONTAINER" grep -E 'MemTotal|MemAvailable' /proc/meminfo)
TOTAL_KIB=$(echo "$MEMINFO" | awk '/MemTotal/ {print $2}')
AVAIL_KIB=$(echo "$MEMINFO" | awk '/MemAvailable/ {print $2}')
AVAIL_MIB=$((AVAIL_KIB / 1024))

echo "== VM memory (read from inside $CONTAINER) =="
echo "MemTotal:     ${TOTAL_KIB} kB ($((TOTAL_KIB / 1024)) MiB)"
echo "MemAvailable: ${AVAIL_KIB} kB (${AVAIL_MIB} MiB)"
echo
echo "== docker stats --no-stream (k3d containers) =="
names=$(docker ps --format '{{.Names}}' | grep -E '^k3d-' || true)
# shellcheck disable=SC2086  # one argument per container name
[ -n "$names" ] && docker stats --no-stream --format '{{.Name}}: {{.MemUsage}} ({{.MemPerc}})' $names || echo "no k3d containers"
echo
echo "== kubectl top node =="
kubectl top node 2>/dev/null || echo "kubectl top node unavailable"
echo

if [ "$AVAIL_MIB" -ge "$THRESHOLD_MIB" ]; then
  echo "GO: MemAvailable ${AVAIL_MIB} MiB >= ${THRESHOLD_MIB} MiB (mode ${MODE})"
  exit 0
fi
echo "NO-GO: MemAvailable ${AVAIL_MIB} MiB < ${THRESHOLD_MIB} MiB (mode ${MODE})" >&2
exit 2