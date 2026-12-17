#!/bin/bash
# scripts/new-namespace.sh creates a working namespace for any name and removes
# it cleanly; it refuses to delete 'default'. See docs/learn/namespaces.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
WHAT="new-namespace.sh creates and removes a team namespace"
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
cleanup() { scripts/new-namespace.sh "$ns" --delete >/dev/null 2>&1 || true; }

command -v kubectl >/dev/null || { echo "FAIL: kubectl required"; exit 1; }

ns="ns-accept-$RANDOM"
env=development

scripts/new-namespace.sh "$ns" --env "$env"
echo "ok: $ns created"

# The binding's data-plane namespace follows dp-<ns>-<project>-<env>-<hash>;
# the live system cuts <ns> to its first 13 characters.
dp=$(kubectl get projectreleasebinding "default-$env" -n "$ns" -o jsonpath='{.status.namespace}')
[[ "$dp" =~ ^dp-${ns:0:13}-default-$env- ]] || { echo "FAIL: unexpected data-plane namespace '$dp'"; exit 1; }
kubectl get ns "$dp" >/dev/null || { echo "FAIL: $dp does not exist"; exit 1; }
echo "ok: $dp exists"

# Re-running is a no-op.
scripts/new-namespace.sh "$ns" --env "$env" >/dev/null
echo "ok: idempotent"

# Deleting 'default' is refused and changes nothing.
before=$(kubectl get environment,project -n default -o name | sort)
if scripts/new-namespace.sh default --delete >/dev/null 2>&1; then
  echo "FAIL: --delete on default exited 0"; exit 1
fi
[ "$before" = "$(kubectl get environment,project -n default -o name | sort)" ] \
  || { echo "FAIL: default changed"; exit 1; }
echo "ok: delete default refused"

scripts/new-namespace.sh "$ns" --delete
! kubectl get ns "$ns" >/dev/null 2>&1 || { echo "FAIL: $ns still exists"; exit 1; }
! kubectl get ns "$dp" >/dev/null 2>&1 || { echo "FAIL: $dp still exists"; exit 1; }
echo "ok: $ns and $dp gone"
