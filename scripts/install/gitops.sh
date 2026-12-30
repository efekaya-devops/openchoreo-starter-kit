#!/bin/bash
# in-cluster Gitea + Argo CD, Application platform-base on platform/base.
# Idempotent. Read docs/learn/gitops-argocd.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

ARGOCD_VERSION="v3.6.3"
ARGOCD_MANIFEST="https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"
GITEA_ADMIN=gitea-admin

# Explicit kubeconfig: never the default one.
KC="$HOME/.kube/k3d-openchoreo.yaml"
kc() { kubectl --kubeconfig "$KC" --context k3d-openchoreo "$@"; }
step() { echo; echo "==> $1"; }
avail_mib() { docker exec k3d-openchoreo-server-0 awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo; }

[ -f "$KC" ] || { echo "fail: $KC missing; run make up first" >&2; exit 1; }
START=$(date +%s)
MEM_BEFORE=$(avail_mib)

# Port-forward to Gitea for the API and git push; closed on exit.
PFLOG=$(mktemp); WORK=$(mktemp -d)
trap 'kill "${PF:-}" 2>/dev/null || true; rm -rf "$PFLOG" "$WORK"' EXIT

step "Gitea"
kc apply -f platform/gitops/gitea.yaml
if ! kc -n gitops get secret gitea-admin >/dev/null 2>&1; then
  kc -n gitops create secret generic gitea-admin \
    --from-literal=username="$GITEA_ADMIN" --from-literal=password="$(openssl rand -hex 16)"
fi
PW=$(kc -n gitops get secret gitea-admin -o jsonpath='{.data.password}' | base64 -d)
kc -n gitops rollout status deploy/gitea --timeout=300s
kc -n gitops exec deploy/gitea -- gitea admin user list 2>/dev/null | grep -w "$GITEA_ADMIN" >/dev/null \
  || kc -n gitops exec deploy/gitea -- gitea admin user create --admin --username "$GITEA_ADMIN" \
       --password "$PW" --email "$GITEA_ADMIN@gitea.local" --must-change-password=false

kc -n gitops port-forward svc/gitea-http :3000 >"$PFLOG" 2>&1 &
PF=$!
for _ in $(seq 30); do
  PORT=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\) .*/\1/p' "$PFLOG" | head -1)
  [ -n "$PORT" ] && break; sleep 1
done
[ -n "${PORT:-}" ] || { echo "fail: port-forward did not start" >&2; exit 1; }
API="http://127.0.0.1:$PORT/api/v1"
gt() { curl -fsS -u "$GITEA_ADMIN:$PW" -H 'Content-Type: application/json' "$@"; }

gt "$API/orgs/platform" >/dev/null 2>&1 || gt -X POST "$API/orgs" -d '{"username":"platform"}' >/dev/null
gt "$API/repos/platform/gitops" >/dev/null 2>&1 \
  || gt -X POST "$API/orgs/platform/repos" -d '{"name":"gitops","default_branch":"main"}' >/dev/null

step "Seed platform/base (only into an empty repo)"
if [ "$(gt "$API/repos/platform/gitops" | jq -r .empty)" = true ]; then
  mkdir -p "$WORK/seed/platform" && cp -R platform/base "$WORK/seed/platform/base"
  git -C "$WORK/seed" init -q -b main
  git -C "$WORK/seed" add -A
  git -C "$WORK/seed" -c user.name=platform -c user.email=platform@gitea.local -c commit.gpgsign=false \
    commit -q -m "Seed platform/base"
  git -C "$WORK/seed" -c credential.helper= push -q \
    "http://$GITEA_ADMIN:$PW@127.0.0.1:$PORT/platform/gitops.git" main
else
  echo "repo not empty: leaving it as is"
fi

step "Argo CD $ARGOCD_VERSION"
kc get ns argocd >/dev/null 2>&1 || kc create ns argocd
kc apply --server-side --force-conflicts -n argocd -f "$ARGOCD_MANIFEST"
# Poll Git every 30-60 s instead of 120-180 s (test 44 waits 180 s). Both pods read it at start.
if [ "$(kc -n argocd get cm argocd-cm -o jsonpath='{.data.timeout\.reconciliation}')" != 30s ]; then
  kc -n argocd patch cm argocd-cm --type merge \
    -p '{"data":{"timeout.reconciliation":"30s","timeout.reconciliation.jitter":"30s"}}'
  kc -n argocd rollout restart deploy/argocd-repo-server statefulset/argocd-application-controller
fi
# Without redis every Application stays Unknown. Its registry (public.ecr.aws) sometimes answers 429; kubelet retries.
kc -n argocd rollout status deploy/argocd-redis --timeout=600s || {
  echo "fail: argocd-redis is not ready; its last events:" >&2
  kc -n argocd get events --field-selector type=Warning --sort-by=.lastTimestamp | grep argocd-redis | tail -5 >&2 || true
  echo "On '429 Too Many Requests': wait a few minutes and run make gitops again." >&2; exit 1; }
kc -n argocd rollout status statefulset/argocd-application-controller --timeout=300s
for d in argocd-repo-server argocd-server argocd-applicationset-controller; do
  kc -n argocd rollout status deploy/$d --timeout=300s
done

step "Repo credential (read-only token, held only in Secret argocd/gitops-repo)"
if ! kc -n argocd get secret gitops-repo >/dev/null 2>&1; then
  gt -X DELETE "$API/users/$GITEA_ADMIN/tokens/argocd-read" >/dev/null 2>&1 || true
  TOKEN=$(gt -X POST "$API/users/$GITEA_ADMIN/tokens" \
    -d '{"name":"argocd-read","scopes":["read:repository"]}' | jq -r .sha1)
  sed "s/__TOKEN__/$TOKEN/" platform/gitops/repo-secret.yaml.tmpl | kc apply -f -
fi

step "Application platform-base"
kc apply -f platform/gitops/application-platform-base.yaml.tmpl
for _ in $(seq 60); do
  st=$(kc -n argocd get app platform-base -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)
  [ "$st" = Synced/Healthy ] && break; sleep 3
done
[ "$st" = Synced/Healthy ] || { echo "fail: platform-base is '$st'" >&2; exit 1; }

echo
echo "gitops ok: platform-base $st, ${ARGOCD_VERSION}, $(($(date +%s) - START)) s,"
echo "MemAvailable ${MEM_BEFORE} MiB before, $(avail_mib) MiB after"
