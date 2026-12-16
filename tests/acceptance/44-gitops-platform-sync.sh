#!/bin/bash
# Argo CD Application platform-base is Synced and Healthy, and a change committed to
# Gitea reaches the cluster within 180 s and is reverted the same way. Skips when
# `make gitops` has not been run. See docs/learn/gitops-argocd.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
WHAT="Argo CD syncs platform/base from Gitea and applies a Git change within 180 s"
acc_finish() {
  local rc="$1"
  if [ "$rc" -eq 0 ]; then
    [ "${ACC_CHILD:-0}" = "1" ] || echo "[PASS] $WHAT"
  else
    echo "[FAIL] $WHAT"
  fi
  exit "$rc"
}
PF=""; WORK=$(mktemp -d)
trap 'rc=$?; restore 2>/dev/null || true; [ -z "$PF" ] || kill "$PF" 2>/dev/null || true; rm -rf "$WORK"; acc_finish "$rc"' EXIT

if ! kubectl get ns argocd >/dev/null 2>&1; then
  WHAT="gitops (skipped: make gitops not run)"
  echo "skip: no argocd namespace (see docs/learn/gitops-argocd.md)"
  exit 0
fi

FILE=platform/base/environments.yaml
KEY=starter-kit.example/gitops-test
status() { kubectl -n argocd get app platform-base -o jsonpath='{.status.sync.status}/{.status.health.status}'; }
live() { kubectl get environment development -n default -o jsonpath="{.metadata.annotations.starter-kit\.example/gitops-test}"; }

# a. Synced and Healthy.
for _ in $(seq 30); do [ "$(status)" = Synced/Healthy ] && break; sleep 2; done
[ "$(status)" = Synced/Healthy ] || { echo "FAIL: platform-base is '$(status)'"; exit 1; }
echo "ok: platform-base Synced/Healthy"

# b. Gitea API through a port-forward, admin login from the Secret.
PW=$(kubectl -n gitops get secret gitea-admin -o jsonpath='{.data.password}' | base64 -d)
kubectl -n gitops port-forward svc/gitea-http :3000 >"$WORK/pf.log" 2>&1 &
PF=$!
for _ in $(seq 30); do
  PORT=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\) .*/\1/p' "$WORK/pf.log" | head -1)
  [ -n "$PORT" ] && break; sleep 1
done
[ -n "${PORT:-}" ] || { echo "FAIL: port-forward to gitea did not start"; exit 1; }
API="http://127.0.0.1:$PORT/api/v1/repos/platform/gitops/contents/$FILE"
gt() { curl -fsS -u "gitea-admin:$PW" -H 'Content-Type: application/json' "$@"; }

# put <content file> <message>: commit the file at $FILE on main.
put() {
  local sha
  sha=$(gt "$API?ref=main" | jq -r .sha)
  jq -n --rawfile c "$1" --arg m "$2" --arg s "$sha" \
    '{content: ($c|@base64), message: $m, sha: $s, branch: "main"}' | gt -X PUT "$API" -d @- >/dev/null
}
gt "$API?ref=main" | jq -r .content | base64 -d >"$WORK/original.yaml"
restore() { put "$WORK/original.yaml" "test 44: revert"; }

# c. Add an annotation to Environment development in Git.
value="t$(date +%s)"
awk -v k="$KEY" -v v="$value" '{print} /openchoreo.dev\/display-name: Development/ {print "    " k ": " v}' \
  "$WORK/original.yaml" >"$WORK/changed.yaml"
cmp -s "$WORK/original.yaml" "$WORK/changed.yaml" && { echo "FAIL: edit did not change the file"; exit 1; }
put "$WORK/changed.yaml" "test 44: annotate development"
echo "ok: committed $KEY=$value to Gitea"

wait_for() { # <expected live value> <what>
  local t0=$SECONDS
  while [ $((SECONDS - t0)) -lt 180 ]; do
    [ "$(live 2>/dev/null)" = "$1" ] && { echo "ok: $2 after $((SECONDS - t0)) s"; return 0; }
    sleep 3
  done
  echo "FAIL: $2 not seen within 180 s (live='$(live 2>/dev/null)')"; return 1
}
wait_for "$value" "annotation on the cluster"

# d. Revert in Git; the annotation goes away.
restore
restore() { :; }  # reverted: nothing for the exit trap to do
echo "ok: reverted in Gitea"
wait_for "" "annotation removed"
for _ in $(seq 30); do [ "$(status)" = Synced/Healthy ] && break; sleep 2; done
[ "$(status)" = Synced/Healthy ] || { echo "FAIL: platform-base is '$(status)' after revert"; exit 1; }
echo "ok: platform-base Synced/Healthy again"
