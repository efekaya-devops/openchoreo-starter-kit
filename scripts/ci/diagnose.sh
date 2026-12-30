#!/usr/bin/env bash
# CI only: after a failure, print what shows why. Never fails.
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"
echo "== docker"; docker ps -a --format '{{.Names}}\t{{.Status}}' 2>&1 | head -20; free -m 2>&1 | head -2
for ctx in "$KUBECONFIG" "$HOME/.kube/k3d-openchoreo-prod.yaml"; do
  [ -f "$ctx" ] || continue
  export KUBECONFIG="$ctx"
  echo "== cluster $(basename "$ctx")"
  kubectl get pods -A -o wide 2>&1 | grep -v -E ' (Running|Completed) ' | head -60
  echo "-- warning events"
  kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp 2>&1 | tail -40
  echo "-- cluster dataplanes"
  kubectl get clusterdataplanes -o jsonpath='{range .items[*]}{.metadata.name}{" connected="}{.status.agentConnection.connected}{"\n"}{end}' 2>&1
  kubectl logs -n openchoreo-data-plane deploy/cluster-agent-dataplane --tail=30 2>&1 | tail -30
  echo "-- releasebindings and components"
  kubectl get releasebindings,components,workflowruns -A 2>&1 | head -40
  for p in $(kubectl get pods -A --no-headers 2>/dev/null | awk '$4 != "Running" && $4 != "Completed" {print $1 "/" $2}' | head -8); do
    echo "-- describe $p"; kubectl describe pod -n "${p%%/*}" "${p##*/}" 2>&1 | tail -25
    echo "-- logs $p"; kubectl logs -n "${p%%/*}" "${p##*/}" --all-containers --tail=40 2>&1 | tail -40
  done
done
exit 0
