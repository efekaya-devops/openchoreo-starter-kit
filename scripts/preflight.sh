#!/usr/bin/env bash
# Checks the machine before a local install: tools, Docker, VM memory, free ports.
# Usage: scripts/preflight.sh [profile]   (default: local; demo needs less memory)
# Exit 0 = go, 1 = something to fix first. Changes nothing.
set -uo pipefail

PROFILE="${1:-local}"
fail=0
ok()   { echo "  ok    $*"; }
bad()  { echo "  FIX   $*"; fail=1; }
warn() { echo "  note  $*"; }

# Memory floors are decisions from measurements in docs/learn/multi-cluster.md
# (full install 5.4 to 6.2 GiB) plus margin; the demo profile measured 2.3 GiB.
case "$PROFILE" in
  demo) need_gib=4 ;;
  *)    need_gib=10 ;;
esac

echo "== tools"
for t in docker k3d kubectl helm curl jq; do
  if command -v "$t" >/dev/null 2>&1; then ok "$t"; else bad "$t not found (see README, Requirements)"; fi
done

echo "== docker"
if docker info >/dev/null 2>&1; then
  ok "docker daemon reachable"
  mem_b=$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0)
  mem_gib=$(awk -v b="$mem_b" 'BEGIN{printf "%.1f", b/1073741824}')
  # MemTotal rounds down; allow 0.5 GiB of slack (a 10 GiB VM reports about 9.7).
  if [ $(( (mem_b + 536870912) / 1073741824 )) -ge "$need_gib" ]; then
    ok "VM memory ${mem_gib} GiB (profile $PROFILE needs ${need_gib} GiB)"
  else
    bad "VM memory ${mem_gib} GiB, profile $PROFILE needs ${need_gib} GiB (Colima: colima start --memory $need_gib --cpu 4)"
  fi
else
  bad "docker daemon not reachable (start Docker Desktop or colima start)"
fi

echo "== ports"
ports="8080 19080 19081"
[ "$PROFILE" = demo ] || ports="$ports 11080"
existing=0
k3d cluster list openchoreo >/dev/null 2>&1 && existing=1
for p in $ports; do
  if (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
    if [ "$existing" = 1 ]; then warn "port $p in use (probably the existing openchoreo cluster)"; else bad "port $p is in use by another program"; fi
  else
    ok "port $p free"
  fi
done

echo "== cluster"
if [ "$existing" = 1 ]; then
  warn "k3d cluster openchoreo already exists: make up skips the install (make down to start over)"
else
  ok "no k3d cluster named openchoreo yet"
fi

echo
if [ "$fail" = 0 ]; then echo "preflight ok"; else echo "preflight: fix the FIX lines above first"; fi
exit "$fail"
