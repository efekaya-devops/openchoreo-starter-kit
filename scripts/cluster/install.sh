#!/usr/bin/env bash
# Installs OpenChoreo (OpenRiti) 1.3.5 on an existing Kubernetes cluster with a LoadBalancer.
# Follows the upstream v1.3.x guide "Run OpenChoreo in Your Environment", Steps 1-7.
# See docs/learn/cluster-install.md. Idempotent: a re-run upgrades in place.
set -euo pipefail

# -- versions: from the guide; where scripts/install/install.sh (k3d) differs it is noted --
OPENCHOREO_CHART_VERSION="1.3.5"
GITHUB_REF="v1.3.5"
GATEWAY_API_VERSION="v1.5.1"
CERT_MANAGER_VERSION="v1.19.4"
ESO_VERSION="2.0.1"
KGATEWAY_VERSION="v2.3.11"   # k3d installer pins v2.3.1; the guide says v2.3.11
OPENBAO_CHART_VERSION="0.25.6"
THUNDER_VERSION="1.0.1"
ARGO_WORKFLOWS_TAG="v4.0.15" # guide only; replaces the chart default v4.0.8
# The guide uses ${versions.*Module} constants that are not in the saved page.
# UNVERIFIED: these are the k3d installer's v1.3.5 pins, assumed equal to the guide's.
LOGS_OPENSEARCH_VERSION="0.7.0"
TRACES_OPENSEARCH_VERSION="0.8.0"
METRICS_PROMETHEUS_VERSION="0.8.0"
EVENTS_OTEL_COLLECTOR_VERSION="0.1.2"

HELM_REPO="oci://ghcr.io/openchoreo/helm-charts"
RAW_BASE="https://raw.githubusercontent.com/openchoreo/openchoreo/${GITHUB_REF}"
CP_NS="openchoreo-control-plane"
DP_NS="openchoreo-data-plane"
WP_NS="openchoreo-workflow-plane"
OBS_NS="openchoreo-observability-plane"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

CONTEXT=""
WITH_BUILD=false
WITH_OBSERVABILITY=false
DOMAIN_IP=""
EKS=false

usage() {
    cat <<EOF
Usage: scripts/cluster/install.sh --context <kube-context> [OPTIONS]

  --context CTX          kubeconfig context to install into (required)
  --with-build           also install the workflow plane (guide Step 6)
  --with-observability   also install the observability plane (guide Step 7)
  --domain-ip IP         use this IP for the nip.io domains of every plane
                         instead of the detected LoadBalancer address
  --eks                  annotate the gateway Services internet-facing (EKS)
  -h, --help             show this help
EOF
}

need_arg() { [[ $# -ge 2 ]] || { echo "ERROR: $1 requires an argument" >&2; exit 1; }; }
while [[ $# -gt 0 ]]; do
    case $1 in
        --context) need_arg "$@"; CONTEXT="$2"; shift 2 ;;
        --with-build) WITH_BUILD=true; shift ;;
        --with-observability) WITH_OBSERVABILITY=true; shift ;;
        --domain-ip) need_arg "$@"; DOMAIN_IP="$2"; shift 2 ;;
        --eks) EKS=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

step() { echo ""; echo "==> $1"; }
info() { echo "    $1"; }
warn() { echo "    WARNING: $1" >&2; }
fail() { echo "ERROR: $1" >&2; exit 1; }
k() { kubectl --context "$CONTEXT" "$@"; }
# Helm 4 applies server-side; AKS's admissionsenforcer edits webhook objects, so a rerun conflicts without --force-conflicts.
HELM_FORCE=()
[[ "$(helm version --short 2>/dev/null)" == v[4-9]* ]] && HELM_FORCE=(--force-conflicts)
h() {
    if [[ "$1" == upgrade ]]; then helm --kube-context "$CONTEXT" "$@" ${HELM_FORCE[@]+"${HELM_FORCE[@]}"}
    else helm --kube-context "$CONTEXT" "$@"; fi
}
# has_release <namespace> <name>: true when the latest revision is deployed
has_release() { h list -n "$1" --deployed -q 2>/dev/null | grep -x "$2" >/dev/null; }

[[ -n "$CONTEXT" ]] || { usage >&2; fail "--context is required"; }
# STARTER_KIT_DENY_CONTEXTS: space-separated glob patterns of contexts this kit must never touch.
read -ra deny <<<"${STARTER_KIT_DENY_CONTEXTS:-}"
for p in ${deny[@]+"${deny[@]}"}; do
    # shellcheck disable=SC2053  # $p unquoted on purpose: glob match
    [[ "$CONTEXT" != $p ]] || fail "context '$CONTEXT' matches STARTER_KIT_DENY_CONTEXTS ('$p')"
done
[[ -z "$DOMAIN_IP" || "$DOMAIN_IP" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || fail "--domain-ip must be an IPv4 address"

# resolve <hostname> -> first IPv4 address, or nothing
resolve() {
    if command -v dig >/dev/null 2>&1; then
        dig +short "$1" A
    else
        nslookup "$1" 2>/dev/null | awk '/^Address:/{print $2}'
    fi | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1 || true
}

wait_svc() {
    local ns=$1
    for _ in $(seq 1 60); do
        k get svc gateway-default -n "$ns" >/dev/null 2>&1 && return 0
        sleep 5
    done
    fail "Service gateway-default did not appear in $ns within 5 minutes"
}

eks_internet_facing() {
    [[ "$EKS" == "true" ]] || return 0
    wait_svc "$1"
    k patch svc gateway-default -n "$1" \
        -p '{"metadata":{"annotations":{"service.beta.kubernetes.io/aws-load-balancer-scheme":"internet-facing"}}}' >/dev/null
}

# lb_ip <namespace> -> IPv4 of the plane's gateway LoadBalancer (or --domain-ip)
lb_ip() {
    local ns=$1 ip host
    if [[ -n "$DOMAIN_IP" ]]; then echo "$DOMAIN_IP"; return 0; fi
    echo "    waiting for a LoadBalancer address on $ns/gateway-default" >&2
    for _ in $(seq 1 120); do
        ip=$(k get svc gateway-default -n "$ns" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
        if [[ -z "$ip" ]]; then
            host=$(k get svc gateway-default -n "$ns" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
            # A cloud LB hostname can take minutes to resolve; keep polling.
            [[ -n "$host" ]] && ip=$(resolve "$host")
        fi
        [[ -n "$ip" ]] && { echo "$ip"; return 0; }
        sleep 5
    done
    fail "no LoadBalancer address for gateway-default in $ns after 10 minutes"
}

# copy_gateway_ca <namespace>: the plane's agent trusts the control plane's cluster-gateway with it
copy_gateway_ca() {
    local ns=$1 ca
    k create namespace "$ns" --dry-run=client -o yaml | k apply -f - >/dev/null
    ca=$(k get secret cluster-gateway-ca -n "$CP_NS" -o jsonpath='{.data.ca\.crt}' | base64 -d)
    k create configmap cluster-gateway-ca --from-literal=ca.crt="$ca" \
        -n "$ns" --dry-run=client -o yaml | k apply -f -
}

# agent_ca <namespace> <certificate>: wait for the agent cert, print its CA
agent_ca() {
    k wait -n "$1" --for=condition=Ready "certificate/$2" --timeout=120s >&2
    k get secret cluster-agent-tls -n "$1" -o jsonpath='{.data.ca\.crt}' | base64 -d
}

# gateway_cert <namespace> <name> <dnsName>...
gateway_cert() {
    local ns=$1 name=$2 d names=""
    shift 2
    for d in "$@"; do names+=$'\n'"    - \"$d\""; done
    k apply -f - <<EOF
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ${name}
  namespace: ${ns}
spec:
  secretName: ${name}
  issuerRef:
    name: openchoreo-ca
    kind: ClusterIssuer
  dnsNames:${names}
  privateKey:
    rotationPolicy: Always
EOF
    k wait --for=condition=Ready "certificate/$name" -n "$ns" --timeout=60s
}

https_port() {
    k get gateway gateway-default -n "$1" -o jsonpath='{.spec.listeners[?(@.protocol=="HTTPS")].port}'
}
port_suffix() { [[ "$1" == "443" ]] || echo ":$1"; }

# Non-fatal reachability check: nip.io and the LB must be reachable from this machine.
probe() {
    local code
    code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 15 "$1" || true)
    if [[ "$code" =~ ^[23] ]]; then info "$1 -> $code"; else warn "$1 -> ${code:-no answer}"; fi
}

preflight() {
    step "Pre-flight checks (context: $CONTEXT)"
    local t missing=()
    for t in kubectl helm curl; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
    command -v dig >/dev/null 2>&1 || command -v nslookup >/dev/null 2>&1 || missing+=("dig or nslookup")
    [[ ${#missing[@]} -eq 0 ]] || fail "missing required tools: ${missing[*]}"
    kubectl config get-contexts "$CONTEXT" >/dev/null 2>&1 \
        || fail "context '$CONTEXT' not found in KUBECONFIG=${KUBECONFIG:-$HOME/.kube/config}"

    local maj min
    read -r maj min < <(k get --raw /version 2>/dev/null \
        | sed -n 's/.*"gitVersion": *"v\([0-9]*\)\.\([0-9]*\).*/\1 \2/p') || true
    [[ -n "${min:-}" ]] || fail "cannot read the server version of '$CONTEXT'"
    (( maj > 1 || (maj == 1 && min >= 34) )) || fail "Kubernetes ${maj}.${min} is too old; 1.34+ is required"
    info "server version ${maj}.${min}"

    k get storageclass -o jsonpath='{range .items[*]}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{"\n"}{end}' \
        | grep -x true >/dev/null || fail "no default StorageClass"
    [[ "$(k auth can-i '*' '*' --all-namespaces 2>/dev/null || true)" == "yes" ]] \
        || fail "cluster-admin is required (kubectl auth can-i '*' '*' --all-namespaces is not 'yes')"
    k get nodes -o custom-columns=NAME:.metadata.name,KERNEL:.status.nodeInfo.kernelVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion,KUBELET:.status.nodeInfo.kubeletVersion

    if has_release "$CP_NS" openchoreo-control-plane; then
        info "already installed, upgrading"
    fi
}

install_prerequisites() {
    step "Installing Gateway API CRDs (${GATEWAY_API_VERSION})"
    k apply --server-side \
        -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"

    step "Installing cert-manager (${CERT_MANAGER_VERSION})"
    h upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
        --namespace cert-manager --create-namespace --version "$CERT_MANAGER_VERSION" \
        --set crds.enabled=true --wait --timeout 180s

    step "Installing External Secrets Operator (${ESO_VERSION})"
    h upgrade --install external-secrets oci://ghcr.io/external-secrets/charts/external-secrets \
        --namespace external-secrets --create-namespace --version "$ESO_VERSION" \
        --set installCRDs=true --wait --timeout 180s

    step "Installing kgateway (${KGATEWAY_VERSION})"
    h upgrade --install kgateway-crds oci://cr.kgateway.dev/kgateway-dev/charts/kgateway-crds \
        --create-namespace --namespace "$CP_NS" --version "$KGATEWAY_VERSION"
    h upgrade --install kgateway oci://cr.kgateway.dev/kgateway-dev/charts/kgateway \
        --namespace "$CP_NS" --create-namespace --version "$KGATEWAY_VERSION"

    step "Installing OpenBao (${OPENBAO_CHART_VERSION}, dev mode)"
    h upgrade --install openbao oci://ghcr.io/openbao/charts/openbao \
        --namespace openbao --create-namespace --version "$OPENBAO_CHART_VERSION" \
        --values "${RAW_BASE}/install/k3d/common/values-openbao.yaml" \
        --wait --timeout 300s

    step "Creating ClusterSecretStore"
    k apply -f - <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: external-secrets-openbao
  namespace: openbao
---
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata:
  name: default
spec:
  provider:
    vault:
      server: "http://openbao.openbao.svc:8200"
      path: "secret"
      version: "v2"
      auth:
        kubernetes:
          mountPath: "kubernetes"
          role: "openchoreo-secret-writer-role"
          serviceAccountRef:
            name: "external-secrets-openbao"
            namespace: "openbao"
EOF
}

setup_tls() {
    step "Creating the self-signed CA"
    k apply -f - <<'EOF'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: selfsigned-bootstrap
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: openchoreo-ca
  namespace: cert-manager
spec:
  isCA: true
  commonName: openchoreo-ca
  secretName: openchoreo-ca-secret
  privateKey:
    algorithm: ECDSA
    size: 256
  issuerRef:
    name: selfsigned-bootstrap
    kind: ClusterIssuer
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: openchoreo-ca
spec:
  ca:
    secretName: openchoreo-ca-secret
EOF
    k wait --for=condition=Ready certificate/openchoreo-ca -n cert-manager --timeout=60s
}

install_control_plane() {
    step "Installing the control plane (placeholder hostnames)"
    # Phase 1 only exists to get a LoadBalancer address. On a re-run it would reset
    # the real hostnames and TLS, so it is skipped when the release exists.
    if has_release "$CP_NS" openchoreo-control-plane; then
        info "release exists, skipping the placeholder install"
    else
        h upgrade --install openchoreo-control-plane "$HELM_REPO/openchoreo-control-plane" \
            --version "$OPENCHOREO_CHART_VERSION" --namespace "$CP_NS" --create-namespace \
            --values - <<'EOF'
openchoreoApi:
  http:
    hostnames:
      - "api.placeholder.tld"
backstage:
  baseUrl: "https://console.placeholder.tld"
  secretName: backstage-secrets
  http:
    hostnames:
      - "console.placeholder.tld"
security:
  oidc:
    issuer: "https://thunder.placeholder.tld"
gateway:
  tls:
    enabled: false
EOF
    fi
    eks_internet_facing "$CP_NS"

    step "Resolving the control plane domain"
    CP_LB_IP=$(lb_ip "$CP_NS")
    CP_BASE_DOMAIN="openchoreo.${CP_LB_IP//./-}.nip.io"
    info "base domain: ${CP_BASE_DOMAIN}"

    step "Creating the control plane TLS certificate"
    gateway_cert "$CP_NS" cp-gateway-tls "*.${CP_BASE_DOMAIN}" "${CP_BASE_DOMAIN}"

    step "Installing ThunderID (${THUNDER_VERSION})"
    # Users, groups and OAuth apps are seeded by a pre-install hook on the first install only.
    curl -fsSL "${RAW_BASE}/install/k3d/common/values-thunder.yaml" \
        | sed "s#http://api.openchoreo.localhost:8080#https://api.${CP_BASE_DOMAIN}#g" \
        | sed "s#http://thunder.openchoreo.localhost:8080#https://thunder.${CP_BASE_DOMAIN}#g" \
        | sed "s#thunder.openchoreo.localhost#thunder.${CP_BASE_DOMAIN}#g" \
        | sed "s#http://openchoreo.localhost:8080#https://console.${CP_BASE_DOMAIN}#g" \
        | sed "s#port: 8080#port: 443#g" \
        | sed 's#scheme: "http"#scheme: "https"#g' \
        | h upgrade --install thunder oci://ghcr.io/thunder-id/helm-charts/thunderid \
            --namespace thunder --create-namespace --version "$THUNDER_VERSION" --values -
    k wait -n thunder --for=condition=available --timeout=300s deployment -l app.kubernetes.io/name=thunderid
    # The API caches ThunderID's signing keys; restart it so a reinstalled ThunderID is trusted.
    k rollout restart deployment/openchoreo-api -n "$CP_NS" >/dev/null 2>&1 || true

    step "Creating the backstage ExternalSecret"
    k apply -f - <<EOF
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: backstage-secrets
  namespace: ${CP_NS}
spec:
  refreshInterval: 1h
  secretStoreRef:
    kind: ClusterSecretStore
    name: default
  target:
    name: backstage-secrets
  data:
    - secretKey: backend-secret
      remoteRef: { key: backstage-backend-secret, property: value }
    - secretKey: client-secret
      remoteRef: { key: backstage-client-secret, property: value }
    - secretKey: jenkins-api-key
      remoteRef: { key: backstage-jenkins-api-key, property: value }
EOF

    step "Configuring the control plane (real hostnames, TLS)"
    h upgrade openchoreo-control-plane "$HELM_REPO/openchoreo-control-plane" \
        --version "$OPENCHOREO_CHART_VERSION" --namespace "$CP_NS" --reuse-values \
        --values - <<EOF
openchoreoApi:
  config:
    server:
      publicUrl: "https://api.${CP_BASE_DOMAIN}"
    security:
      authentication:
        jwt:
          jwks:
            skip_tls_verify: true
  http:
    hostnames:
      - "api.${CP_BASE_DOMAIN}"
backstage:
  secretName: backstage-secrets
  baseUrl: "https://console.${CP_BASE_DOMAIN}"
  http:
    hostnames:
      - "console.${CP_BASE_DOMAIN}"
  auth:
    redirectUrls:
      - "https://console.${CP_BASE_DOMAIN}/api/auth/openchoreo-auth/handler/frame"
  extraEnv:
    - name: NODE_TLS_REJECT_UNAUTHORIZED
      value: "0"
security:
  oidc:
    issuer: "https://thunder.${CP_BASE_DOMAIN}"
    jwksUrl: "https://thunder.${CP_BASE_DOMAIN}/oauth2/jwks"
    authorizationUrl: "https://thunder.${CP_BASE_DOMAIN}/oauth2/authorize"
    tokenUrl: "https://thunder.${CP_BASE_DOMAIN}/oauth2/token"
gateway:
  tls:
    enabled: true
    hostname: "*.${CP_BASE_DOMAIN}"
    certificateRefs:
      - name: cp-gateway-tls
EOF
    h upgrade thunder oci://ghcr.io/thunder-id/helm-charts/thunderid \
        --namespace thunder --version "$THUNDER_VERSION" --reuse-values \
        --set "httproute.hostnames[0]=thunder.${CP_BASE_DOMAIN}"

    step "Waiting for the control plane"
    k wait -n "$CP_NS" --for=condition=available --timeout=300s deployment --all
    k wait -n "$CP_NS" --for=condition=Ready certificate/cluster-gateway-ca --timeout=120s
    probe "https://thunder.${CP_BASE_DOMAIN}/health/readiness"
    probe "https://api.${CP_BASE_DOMAIN}/health"
    probe "https://console.${CP_BASE_DOMAIN}/"
}

install_default_resources() {
    step "Installing default resources"
    k label namespace default openchoreo.dev/control-plane=true --overwrite
    k apply -f "${RAW_BASE}/samples/getting-started/all.yaml"
}

install_data_plane() {
    step "Installing the data plane"
    copy_gateway_ca "$DP_NS"
    if has_release "$DP_NS" openchoreo-data-plane; then
        info "release exists, skipping the TLS-off first install"
    else
        h upgrade --install openchoreo-data-plane "$HELM_REPO/openchoreo-data-plane" \
            --version "$OPENCHOREO_CHART_VERSION" --namespace "$DP_NS" --create-namespace \
            --set gateway.tls.enabled=false
    fi
    eks_internet_facing "$DP_NS"

    step "Resolving the data plane domain"
    DP_LB_IP=$(lb_ip "$DP_NS")
    DP_DOMAIN="apps.openchoreo.${DP_LB_IP//./-}.nip.io"
    info "domain: *.${DP_DOMAIN}"
    if [[ -z "$DOMAIN_IP" && "$DP_LB_IP" == "$CP_LB_IP" ]]; then
        # Guide: a single-IP LB needs distinct gateway ports per plane. Not scripted.
        warn "control and data plane share LoadBalancer IP $DP_LB_IP; both gateways listen on the same ports"
    fi

    step "Enabling TLS on the data plane"
    gateway_cert "$DP_NS" dp-gateway-tls "*.${DP_DOMAIN}" "${DP_DOMAIN}"
    h upgrade openchoreo-data-plane "$HELM_REPO/openchoreo-data-plane" \
        --version "$OPENCHOREO_CHART_VERSION" --namespace "$DP_NS" --reuse-values \
        --values - <<EOF
gateway:
  tls:
    enabled: true
    hostname: "*.${DP_DOMAIN}"
    certificateRefs:
      - name: dp-gateway-tls
EOF

    step "Registering the data plane"
    local ca http_port
    ca=$(agent_ca "$DP_NS" cluster-agent-dataplane-tls)
    http_port=$(k get gateway gateway-default -n "$DP_NS" -o jsonpath='{.spec.listeners[?(@.name=="http")].port}')
    DP_HTTPS_PORT=$(https_port "$DP_NS")
    k apply -f - <<EOF
apiVersion: openchoreo.dev/v1alpha1
kind: ClusterDataPlane
metadata:
  name: default
spec:
  planeID: default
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
          host: ${DP_DOMAIN}
          listenerName: http
          port: ${http_port}
        https:
          host: ${DP_DOMAIN}
          listenerName: https
          port: ${DP_HTTPS_PORT}
        name: gateway-default
        namespace: ${DP_NS}
EOF
}

install_workflow_plane() {
    step "Installing the workflow plane"
    copy_gateway_ca "$WP_NS"
    h upgrade --install openchoreo-workflow-plane "$HELM_REPO/openchoreo-workflow-plane" \
        --version "$OPENCHOREO_CHART_VERSION" --namespace "$WP_NS" --create-namespace \
        --set clusterAgent.tls.generateCerts=true \
        --set argo-workflows.images.tag="$ARGO_WORKFLOWS_TAG"

    step "Installing workflow templates (images go to ttl.sh, 24h expiry)"
    k apply \
        -f "${RAW_BASE}/samples/getting-started/workflow-templates/checkout-source.yaml" \
        -f "${RAW_BASE}/samples/getting-started/workflow-templates.yaml" \
        -f "${RAW_BASE}/samples/getting-started/workflow-templates/publish-image.yaml"
    curl -fsSL "${RAW_BASE}/samples/getting-started/workflow-templates/generate-workload.yaml" \
        | sed "s#https://host.k3d.internal:8080/oauth2/token#https://thunder.${CP_BASE_DOMAIN}/oauth2/token#g" \
        | sed "s#http://host.k3d.internal:8080#https://api.${CP_BASE_DOMAIN}#g" \
        | k apply -f -

    step "Registering the workflow plane"
    local ca
    ca=$(agent_ca "$WP_NS" cluster-agent-workflowplane-tls)
    k apply -f - <<EOF
apiVersion: openchoreo.dev/v1alpha1
kind: ClusterWorkflowPlane
metadata:
  name: default
spec:
  planeID: default
  clusterAgent:
    clientCA:
      value: |
$(echo "$ca" | sed 's/^/        /')
  secretStoreRef:
    name: default
EOF
}

install_observability_plane() {
    step "Installing the observability plane"
    copy_gateway_ca "$OBS_NS"
    k apply -f - <<EOF
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: opensearch-admin-credentials
  namespace: ${OBS_NS}
spec:
  refreshInterval: 1h
  secretStoreRef:
    kind: ClusterSecretStore
    name: default
  target:
    name: opensearch-admin-credentials
  data:
    - secretKey: username
      remoteRef: { key: opensearch-username, property: value }
    - secretKey: password
      remoteRef: { key: opensearch-password, property: value }
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: observer-secret
  namespace: ${OBS_NS}
spec:
  refreshInterval: 1h
  secretStoreRef:
    kind: ClusterSecretStore
    name: default
  target:
    name: observer-secret
  data:
    - secretKey: UID_RESOLVER_OAUTH_CLIENT_SECRET
      remoteRef: { key: observer-oauth-client-secret, property: value }
EOF
    k wait -n "$OBS_NS" --for=condition=Ready \
        externalsecret/opensearch-admin-credentials externalsecret/observer-secret --timeout=60s

    if has_release "$OBS_NS" openchoreo-observability-plane; then
        info "release exists, skipping the TLS-off first install"
    else
        h upgrade --install openchoreo-observability-plane "$HELM_REPO/openchoreo-observability-plane" \
            --version "$OPENCHOREO_CHART_VERSION" --namespace "$OBS_NS" --create-namespace \
            --timeout 25m --values - <<EOF
# Chart 1.3.5 refuses its own .invalid placeholders; the guide's Step 7 does not set these.
# OBSERVER_BASE_URL gets its real value in the TLS upgrade below, once the LB IP is known.
observer:
  openSearchSecretName: opensearch-admin-credentials
  secretName: observer-secret
  controlPlaneApiUrl: "https://api.${CP_BASE_DOMAIN}"
  extraEnvs:
    - name: OBSERVER_BASE_URL
      value: "https://observer.pending.example"
    - name: AUTHZ_TIMEOUT
      value: "30s"
gateway:
  tls:
    enabled: false
EOF
    fi

    step "Installing observability modules (logs, metrics, traces)"
    h upgrade --install observability-logs-opensearch "$HELM_REPO/observability-logs-opensearch" \
        --create-namespace --namespace "$OBS_NS" --version "$LOGS_OPENSEARCH_VERSION" \
        --set openSearchSetup.openSearchSecretName="opensearch-admin-credentials" \
        --set adapter.openSearchSecretName="opensearch-admin-credentials" \
        --set auditLogs.enabled=true \
        --set fluentBitCustomizations.clusterInstance=openchoreo
    # Fluent Bit runs on the host network. The chart's namespace NetworkPolicy admits only pods, so on
    # a multi-node Cilium cluster Fluent Bit on other nodes never reaches OpenSearch (its init waits forever).
    # ponytail: Cilium only; other policy engines need an ipBlock rule for the node subnet.
    if k get crd ciliumnetworkpolicies.cilium.io >/dev/null 2>&1; then
        k apply -f - <<EOF
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: starter-kit-nodes-to-opensearch
  namespace: ${OBS_NS}
spec:
  endpointSelector:
    matchLabels: { app.kubernetes.io/name: opensearch }
  ingress:
    - fromEntities: [remote-node, host]
      toPorts: [{ ports: [{ port: "9200", protocol: TCP }] }]
EOF
    fi
    h upgrade --install observability-metrics-prometheus "$HELM_REPO/observability-metrics-prometheus" \
        --create-namespace --namespace "$OBS_NS" --version "$METRICS_PROMETHEUS_VERSION"
    h upgrade --install observability-traces-opensearch "$HELM_REPO/observability-tracing-opensearch" \
        --create-namespace --namespace "$OBS_NS" --version "$TRACES_OPENSEARCH_VERSION" \
        --set openSearch.enabled=false \
        --set openSearchSetup.openSearchSecretName="opensearch-admin-credentials"

    # UNVERIFIED: the guide only patches the control and data plane Services for EKS.
    eks_internet_facing "$OBS_NS"

    step "Resolving the observer domain"
    local obs_ip obs_base obs_domain
    obs_ip=$(lb_ip "$OBS_NS")
    obs_base="openchoreo.observability.${obs_ip//./-}.nip.io"
    obs_domain="observer.${obs_base}"
    info "observer: ${obs_domain}"

    step "Enabling TLS on the observability plane"
    gateway_cert "$OBS_NS" obs-gateway-tls "*.${obs_base}" "${obs_domain}"
    h upgrade openchoreo-observability-plane "$HELM_REPO/openchoreo-observability-plane" \
        --version "$OPENCHOREO_CHART_VERSION" --namespace "$OBS_NS" --reuse-values \
        --timeout 10m --values - <<EOF
observer:
  openSearchSecretName: opensearch-admin-credentials
  secretName: observer-secret
  controlPlaneApiUrl: "https://api.${CP_BASE_DOMAIN}"
  # ponytail: assumes the chart's default httpsPort 443; a single-IP LB needs its port here.
  extraEnvs:
    - name: OBSERVER_BASE_URL
      value: "https://${obs_domain}"
    - name: AUTHZ_TIMEOUT
      value: "30s"
  http:
    hostnames:
      - "observer.${obs_base}"
  cors:
    allowedOrigins:
      - "https://console.${CP_BASE_DOMAIN}"
  authzTlsInsecureSkipVerify: true
  audit:
    enabled: true
security:
  oidc:
    issuer: "https://thunder.${CP_BASE_DOMAIN}"
    jwksUrl: "https://thunder.${CP_BASE_DOMAIN}/oauth2/jwks"
    tokenUrl: "https://thunder.${CP_BASE_DOMAIN}/oauth2/token"
    jwksUrlTlsInsecureSkipVerify: "true"
    uidResolverTlsInsecureSkipVerify: "true"
gateway:
  tls:
    enabled: true
    hostname: "*.${obs_base}"
    certificateRefs:
      - name: obs-gateway-tls
EOF

    step "Registering the observability plane"
    local ca observer_url
    ca=$(agent_ca "$OBS_NS" cluster-agent-observabilityplane-tls)
    observer_url="https://${obs_domain}$(port_suffix "$(https_port "$OBS_NS")")"
    k apply -f - <<EOF
apiVersion: openchoreo.dev/v1alpha1
kind: ClusterObservabilityPlane
metadata:
  name: default
spec:
  planeID: default
  clusterAgent:
    clientCA:
      value: |
$(echo "$ca" | sed 's/^/        /')
  observerURL: ${observer_url}
EOF

    step "Linking planes to the observability plane"
    k patch clusterdataplane default --type merge \
        -p '{"spec":{"observabilityPlaneRef":{"kind":"ClusterObservabilityPlane","name":"default"}}}'
    # The guide patches this unconditionally; skip it when there is no workflow plane.
    if k get clusterworkflowplane default >/dev/null 2>&1; then
        k patch clusterworkflowplane default --type merge \
            -p '{"spec":{"observabilityPlaneRef":{"kind":"ClusterObservabilityPlane","name":"default"}}}'
    fi

    step "Enabling the API audit log"
    h upgrade openchoreo-control-plane "$HELM_REPO/openchoreo-control-plane" \
        --version "$OPENCHOREO_CHART_VERSION" --namespace "$CP_NS" --reuse-values \
        --set openchoreoApi.config.audit.enabled=true \
        --set openchoreoApi.config.audit.observabilityPlaneRef.kind=ClusterObservabilityPlane \
        --set openchoreoApi.config.audit.observabilityPlaneRef.name=default
    k rollout status deployment/openchoreo-api -n "$CP_NS" --timeout=180s

    step "Installing the Kubernetes events collector"
    h upgrade --install observability-events-otel-collector "$HELM_REPO/observability-events-otel-collector" \
        --namespace "$OBS_NS" --version "$EVENTS_OTEL_COLLECTOR_VERSION" -f - <<'EOF'
collector:
  extraEnv:
    - name: OPENSEARCH_USERNAME
      valueFrom:
        secretKeyRef:
          name: opensearch-admin-credentials
          key: username
    - name: OPENSEARCH_PASSWORD
      valueFrom:
        secretKeyRef:
          name: opensearch-admin-credentials
          key: password
extraExtensions:
  basicauth/opensearch:
    client_auth:
      username: ${env:OPENSEARCH_USERNAME}
      password: ${env:OPENSEARCH_PASSWORD}
exporters:
  opensearch:
    logs_index: "k8s-events"
    logs_index_time_format: "yyyy-MM-dd"
    http:
      endpoint: "https://opensearch:9200"
      tls:
        insecure_skip_verify: true
      auth:
        authenticator: basicauth/opensearch
pipelineExporters:
  - opensearch
EOF
    probe "${observer_url}/health"
}

# The env file reflects the cluster, not this run's flags, so a re-run without
# --with-observability keeps OBSERVER_URL for a plane installed earlier.
write_env() {
    local file wb=false wo=false observer
    file="$ROOT/.cluster/${CONTEXT//[^A-Za-z0-9._-]/_}.env"
    k get clusterworkflowplane default >/dev/null 2>&1 && wb=true
    observer=$(k get clusterobservabilityplane default -o jsonpath='{.spec.observerURL}' 2>/dev/null || true)
    [[ -n "$observer" ]] && wo=true
    mkdir -p "$ROOT/.cluster"
    {
        echo "CONTEXT=${CONTEXT}"
        echo "CP_BASE_DOMAIN=${CP_BASE_DOMAIN}"
        echo "DP_DOMAIN=${DP_DOMAIN}"
        echo "CONSOLE_URL=https://console.${CP_BASE_DOMAIN}"
        echo "API_URL=https://api.${CP_BASE_DOMAIN}"
        echo "THUNDER_URL=https://thunder.${CP_BASE_DOMAIN}"
        # App URL: https://<env>-<namespace>.<suffix>[:<port>]/<component>-<endpoint>/...
        echo "DP_GATEWAY_HOST_SUFFIX=${DP_DOMAIN}"
        echo "DP_HTTPS_PORT=${DP_HTTPS_PORT}"
        echo "WITH_BUILD=${wb}"
        echo "WITH_OBSERVABILITY=${wo}"
        if [[ "$wo" == "true" ]]; then echo "OBSERVER_URL=${observer}"; fi
    } > "$file"
    ENV_FILE="$file"
}

main() {
    preflight
    install_prerequisites
    setup_tls
    install_control_plane
    install_default_resources
    install_data_plane
    if [[ "$WITH_BUILD" == "true" ]]; then install_workflow_plane; fi
    if [[ "$WITH_OBSERVABILITY" == "true" ]]; then install_observability_plane; fi
    write_env

    step "OpenChoreo installation complete"
    info "Console:  https://console.${CP_BASE_DOMAIN}  (self-signed certificate: accept the browser warning)"
    info "Login:    admin@openchoreo.dev / Admin@123  (published default, change it)"
    info "API:      https://api.${CP_BASE_DOMAIN}"
    info "Apps:     https://<env>-<namespace>.${DP_DOMAIN}$(port_suffix "$DP_HTTPS_PORT")"
    info "Env file: ${ENV_FILE}"
    info "Remove:   scripts/cluster/uninstall.sh --context ${CONTEXT}"
}

main
