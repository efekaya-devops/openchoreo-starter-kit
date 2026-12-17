#!/usr/bin/env bash
# Removes what scripts/cluster/install.sh installed: the guide's Cleanup section.
# DESTRUCTIVE. See docs/learn/cluster-install.md for what it leaves behind.
set -euo pipefail

CONTEXT=""
YES=false
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() { echo "Usage: scripts/cluster/uninstall.sh --context <kube-context> [--yes]"; }
while [[ $# -gt 0 ]]; do
    case $1 in
        --context) [[ $# -ge 2 ]] || { usage >&2; exit 1; }; CONTEXT="$2"; shift 2 ;;
        --yes) YES=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

step() { echo ""; echo "==> $1"; }
fail() { echo "ERROR: $1" >&2; exit 1; }
k() { kubectl --context "$CONTEXT" "$@"; }
h() { helm --kube-context "$CONTEXT" "$@"; }

[[ -n "$CONTEXT" ]] || { usage >&2; fail "--context is required"; }
# STARTER_KIT_DENY_CONTEXTS: space-separated glob patterns of contexts this kit must never touch.
read -ra deny <<<"${STARTER_KIT_DENY_CONTEXTS:-}"
for p in ${deny[@]+"${deny[@]}"}; do
    # shellcheck disable=SC2053  # $p unquoted on purpose: glob match
    [[ "$CONTEXT" != $p ]] || fail "context '$CONTEXT' matches STARTER_KIT_DENY_CONTEXTS ('$p')"
done
kubectl config get-contexts "$CONTEXT" >/dev/null 2>&1 || fail "context '$CONTEXT' not found"

if [[ "$YES" != "true" ]]; then
    read -r -p "Remove OpenChoreo and its prerequisites from context '$CONTEXT'? [y/N] " ans || ans=""
    [[ "$ans" == "y" || "$ans" == "Y" ]] || { echo "aborted"; exit 1; }
fi

# uninstall <namespace> <release>: skip releases that are not there
uninstall() {
    if h status "$2" -n "$1" >/dev/null 2>&1; then
        h uninstall "$2" -n "$1"
    else
        echo "    $2 not installed, skipping"
    fi
}

step "Deleting plane registrations"
for r in clusterdataplane clusterworkflowplane clusterobservabilityplane; do
    k delete "$r" default --ignore-not-found --timeout=2m 2>/dev/null || true
done

step "Uninstalling OpenChoreo planes and prerequisites"
# The four observability modules are not in the guide's list; their namespace delete
# would leave their cluster-scoped objects behind.
for rel in observability-events-otel-collector observability-traces-opensearch \
    observability-metrics-prometheus observability-logs-opensearch openchoreo-observability-plane; do
    uninstall openchoreo-observability-plane "$rel"
done
uninstall openchoreo-workflow-plane openchoreo-workflow-plane
uninstall openchoreo-data-plane openchoreo-data-plane
uninstall openchoreo-control-plane openchoreo-control-plane
uninstall thunder thunder
uninstall openbao openbao
uninstall openchoreo-control-plane kgateway
# The guide runs this without -n; the release lives in openchoreo-control-plane.
uninstall openchoreo-control-plane kgateway-crds
uninstall external-secrets external-secrets
uninstall cert-manager cert-manager

step "Deleting namespaces"
k delete namespace openchoreo-control-plane thunder openbao openchoreo-data-plane \
    openchoreo-workflow-plane openchoreo-observability-plane external-secrets cert-manager \
    --ignore-not-found --timeout=10m || echo "    WARNING: some namespaces are still terminating" >&2

rm -f "$ROOT/.cluster/${CONTEXT//[^A-Za-z0-9._-]/_}.env"
step "Done. Left behind: CRDs, the default namespace label and sample resources (see docs/learn/cluster-install.md)"
