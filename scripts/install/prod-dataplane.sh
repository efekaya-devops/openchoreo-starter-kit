#!/bin/bash
# second k3d cluster `openchoreo-prod` as data plane `prod`,
# registered on the first cluster. Idempotent: every step is skipped or re-applied.
# Needs the control-plane cluster-gateway exposed first, see docs/learn/multi-cluster.md.
set -euo pipefail

cd "$(dirname "$0")/../.."

# Same pins as scripts/install/install.sh.
GATEWAY_API_VERSION="v1.5.1"
CERT_MANAGER_VERSION="v1.19.4"
ESO_VERSION="2.0.1"
KGATEWAY_VERSION="v2.3.1"
OC_VERSION="1.3.5"
RAW="https://raw.githubusercontent.com/openchoreo/openchoreo/v${OC_VERSION}"
HELM_REPO="oci://ghcr.io/openchoreo/helm-charts"
NS=openchoreo-data-plane

# Explicit kubeconfigs: never the default one.
CP_KC="$HOME/.kube/k3d-openchoreo.yaml"
PROD_KC="$HOME/.kube/k3d-openchoreo-prod.yaml"
kc() { kubectl --kubeconfig "$CP_KC" --context k3d-openchoreo "$@"; }
kp() { kubectl --kubeconfig "$PROD_KC" --context k3d-openchoreo-prod "$@"; }
hp() { helm --kubeconfig "$PROD_KC" --kube-context k3d-openchoreo-prod "$@"; }
step() { echo; echo "==> $1"; }

# host_entry <kubectl fn> <docker network>: make host.k3d.internal resolvable in cluster DNS.
# k3d adds it to CoreDNS NodeHosts at create, but k3s rewrites NodeHosts when the node
# restarts (docker restart, Colima restart) and the entry is gone. It points at the docker
# network gateway (the VM), where the clusters publish their ports.
host_entry() {
  local k="$1" gw hosts
  "$k" -n kube-system get configmap coredns -o jsonpath='{.data.NodeHosts}' | grep host.k3d.internal >/dev/null && return 0
  gw=$(docker network inspect "$2" -f '{{(index .IPAM.Config 0).Gateway}}')
  hosts=$("$k" -n kube-system get configmap coredns -o jsonpath='{.data.NodeHosts}')
  "$k" -n kube-system patch configmap coredns --type merge \
    -p "$(jq -nc --arg h "$hosts"$'\n'"$gw host.k3d.internal" '{data:{NodeHosts:$h}}')"
}

[ -f "$CP_KC" ] || { echo "fail: $CP_KC missing; run make up first" >&2; exit 1; }

step "Expose the control-plane cluster-gateway"
if kc get gateway gateway-default -n openchoreo-control-plane \
  -o jsonpath='{.spec.listeners[*].name}' | grep -w tls-passthrough >/dev/null; then
  echo "tls-passthrough listener exists: skipping helm upgrade"
else
  # --force-conflicts: the chart takes over the cluster-gateway-ca ConfigMap that
  # install.sh created with kubectl apply.
  helm --kubeconfig "$CP_KC" --kube-context k3d-openchoreo upgrade openchoreo-control-plane \
    "$HELM_REPO/openchoreo-control-plane" --version "$OC_VERSION" --namespace openchoreo-control-plane \
    --reuse-values --force-conflicts -f platform/multicluster/values-cp-gateway.yaml
  # The gateway loads its serving cert at start: restart it to serve the new dnsNames.
  kc wait -n openchoreo-control-plane --for=condition=Ready certificate/cluster-gateway-tls --timeout=120s
  kc -n openchoreo-control-plane rollout restart deploy/cluster-gateway
  kc -n openchoreo-control-plane rollout status deploy/cluster-gateway --timeout=120s
fi
# The chart renders that ConfigMap with a placeholder; put the real CA back (as install.sh does).
kc wait -n openchoreo-control-plane --for=condition=Ready certificate/cluster-gateway-ca --timeout=120s
kc get secret cluster-gateway-ca -n openchoreo-control-plane -o jsonpath='{.data.ca\.crt}' | base64 -d \
  >"${TMPDIR:-/tmp}/cp-gw-ca.crt"
kc create configmap cluster-gateway-ca --from-file=ca.crt="${TMPDIR:-/tmp}/cp-gw-ca.crt" \
  -n openchoreo-control-plane --dry-run=client -o yaml | kc apply -f -
for _ in $(seq 24); do
  kc get gateway gateway-default -n openchoreo-control-plane \
    -o jsonpath='{range .status.listeners[*]}{.name}={.conditions[?(@.type=="Accepted")].status} {end}' \
    | grep 'tls-passthrough=True' >/dev/null && break
  sleep 5
done
# The gateway upgrade above drops the agent's connection; it retries every 5 s (a GitHub amd64 runner checked too early).
for _ in $(seq 36); do
  [ "$(kc get clusterdataplane default -o jsonpath='{.status.agentConnection.connected}')" = true ] && break
  sleep 5
done
[ "$(kc get clusterdataplane default -o jsonpath='{.status.agentConnection.connected}')" = true ] || {
  echo "fail: agent of plane default not connected after 180 s" >&2; exit 1; }

step "host.k3d.internal on the first cluster"
host_entry kc k3d-openchoreo

step "VM inotify instances"
# A second k3s node needs > 128 (VM default); lost on every colima restart.
docker run --rm --privileged --entrypoint sh rancher/k3s:v1.36.1-k3s1 -c \
  '[ "$(cat /proc/sys/fs/inotify/max_user_instances)" -ge 1024 ] || echo 1024 > /proc/sys/fs/inotify/max_user_instances'

step "Cluster openchoreo-prod"
if k3d cluster list openchoreo-prod >/dev/null 2>&1; then
  echo "exists: skipping"
else
  # Colima's embedded DNS breaks k3d's DNS fix.
  docker info --format '{{.Name}}' 2>/dev/null | grep -i colima >/dev/null && export K3D_FIX_DNS=0
  KUBECONFIG="$PROD_KC" k3d cluster create --config platform/multicluster/config-prod.yaml \
    --kubeconfig-switch-context=false
fi

step "Prerequisites (Gateway API, cert-manager, External Secrets, kgateway)"
kp apply --server-side \
  -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
hp upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --namespace cert-manager --create-namespace --version "$CERT_MANAGER_VERSION" \
  --set crds.enabled=true --wait --timeout 180s
hp upgrade --install external-secrets oci://ghcr.io/external-secrets/charts/external-secrets \
  --namespace external-secrets --create-namespace --version "$ESO_VERSION" \
  --set installCRDs=true --wait --timeout 180s
hp upgrade --install kgateway-crds oci://cr.kgateway.dev/kgateway-dev/charts/kgateway-crds \
  --create-namespace --namespace "$NS" --version "$KGATEWAY_VERSION"
hp upgrade --install kgateway oci://cr.kgateway.dev/kgateway-dev/charts/kgateway \
  --create-namespace --namespace "$NS" --version "$KGATEWAY_VERSION"

step "CoreDNS rewrite and cluster-gateway CA"
kp apply -f "$RAW/install/k3d/common/coredns-custom.yaml"
host_entry kp k3d-openchoreo-prod
# CoreDNS imports custom/*.override only at start: restart it to pick the rewrite up.
kp -n kube-system rollout restart deploy/coredns
kp -n kube-system rollout status deploy/coredns --timeout=120s
kp create namespace "$NS" --dry-run=client -o yaml | kp apply -f -
kc get configmap cluster-gateway-ca -n openchoreo-control-plane -o jsonpath='{.data.ca\.crt}' >"${TMPDIR:-/tmp}/prod-gw-ca.crt"
kp create configmap cluster-gateway-ca --from-file=ca.crt="${TMPDIR:-/tmp}/prod-gw-ca.crt" \
  -n "$NS" --dry-run=client -o yaml | kp apply -f -

step "OpenBao (dev mode)"
if kp get clustersecretstore default >/dev/null 2>&1; then
  echo "ClusterSecretStore default exists: skipping"
else
  # Upstream setup.sh can run `kubectl wait` before the pod exists; a retry fixes that.
  for _ in 1 2 3; do
    curl -fsSL "$RAW/install/prerequisites/openbao/setup.sh" \
      | KUBECONFIG="$PROD_KC" bash -s -- --dev --seed-dev-secrets --kube-context k3d-openchoreo-prod && break
    sleep 10
  done
  kp get clustersecretstore default >/dev/null
fi

step "Data-plane chart (planeID prod)"
hp upgrade --install openchoreo-data-plane "$HELM_REPO/openchoreo-data-plane" --version "$OC_VERSION" \
  --namespace "$NS" --create-namespace \
  --set clusterAgent.serverUrl=wss://cluster-gateway.openchoreo.localhost:8443/ws \
  --set clusterAgent.planeID=prod \
  --set gateway.httpPort=19080 --set gateway.httpsPort=19443 --set gateway.tls.enabled=false
kp wait -n "$NS" --for=condition=available --timeout=300s deployment --all

step "Register ClusterDataPlane prod on the first cluster"
kp wait -n "$NS" --for=condition=Ready certificate/cluster-agent-dataplane-tls --timeout=120s
ca=$(kp get secret cluster-agent-tls -n "$NS" -o jsonpath='{.data.ca\.crt}' | base64 -d)
# Generated, not in platform/base: the CA is specific to this cluster.
kc apply -f - <<YAML
apiVersion: openchoreo.dev/v1alpha1
kind: ClusterDataPlane
metadata:
  name: prod
spec:
  planeID: prod
  clusterAgent:
    clientCA:
      value: |
$(echo "$ca" | sed 's/^/        /')
  secretStoreRef:
    name: default
  gateway:
    ingress:
      external:
        http:
          host: openchoreoapis.localhost
          listenerName: http
          port: 19080
        name: gateway-default
        namespace: $NS
YAML

step "Wait for the agent to connect"
# kubelet retries a missing cert Secret mount with backoff up to about 2 minutes (seen on a GitHub amd64 runner).
for _ in $(seq 60); do
  [ "$(kc get clusterdataplane prod -o jsonpath='{.status.agentConnection.connected}')" = true ] && {
    echo "ok: clusterdataplane/prod connected"; exit 0; }
  sleep 5
done
echo "fail: clusterdataplane/prod not connected after 300 s" >&2
exit 1
