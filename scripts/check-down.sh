#!/bin/bash
# Destructive: deletes the k3d clusters `openchoreo` and `openchoreo-prod` (if present) and their kubeconfigs,
# then verifies neither is left behind. Never run this from the acceptance suite.
set -euo pipefail

CLUSTER=openchoreo
KUBECONFIG_FILE="${HOME}/.kube/k3d-openchoreo.yaml"

if k3d cluster list "$CLUSTER" >/dev/null 2>&1; then
  echo "deleting k3d cluster $CLUSTER"
  k3d cluster delete "$CLUSTER"
else
  echo "k3d cluster $CLUSTER not present: skipping delete"
fi

if [ -f "$KUBECONFIG_FILE" ]; then
  echo "removing kubeconfig $KUBECONFIG_FILE"
  rm -f "$KUBECONFIG_FILE"
fi

PROD=openchoreo-prod
PROD_KUBECONFIG="${HOME}/.kube/k3d-openchoreo-prod.yaml"
if k3d cluster list "$PROD" >/dev/null 2>&1; then
  echo "deleting k3d cluster $PROD"
  k3d cluster delete "$PROD"
fi
rm -f "$PROD_KUBECONFIG"

# Assert the cluster is gone from the k3d cluster list.
if k3d cluster list --no-headers 2>/dev/null | awk '{print $1}' | grep -x "$CLUSTER" >/dev/null; then
  echo "fail: cluster $CLUSTER still listed by k3d"
  exit 1
fi
if k3d cluster list --no-headers 2>/dev/null | awk '{print $1}' | grep -x "$PROD" >/dev/null; then
  echo "fail: cluster $PROD still listed by k3d"
  exit 1
fi
[ ! -f "$PROD_KUBECONFIG" ] || { echo "fail: kubeconfig $PROD_KUBECONFIG still exists"; exit 1; }
[ ! -f "$KUBECONFIG_FILE" ] || { echo "fail: kubeconfig $KUBECONFIG_FILE still exists"; exit 1; }

echo "ok: $CLUSTER (and $PROD if present) torn down, kubeconfigs removed"