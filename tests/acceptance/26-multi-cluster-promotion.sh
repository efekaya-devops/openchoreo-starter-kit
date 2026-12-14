#!/bin/bash
# Multi-cluster promotion: the production environment runs
# on the second data plane `prod`. Promotes the hello sample to production
# and checks the workload Deployment + gateway route land on the prod
# cluster (19081), not the first one. Skips when no prod cluster exists.
# Idempotent: kubectl apply everywhere. See docs/learn/multi-cluster-promotion.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
WHAT="hello production runs on the second data plane (prod, HTTP 200 via 19081)"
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

command -v kubectl >/dev/null || { echo "FAIL: kubectl required"; exit 1; }
command -v curl >/dev/null || { echo "FAIL: curl required"; exit 1; }

# a. Preconditions. No prod cluster at all = skip (single-cluster installs).
if ! k3d cluster list openchoreo-prod >/dev/null 2>&1; then
  WHAT="multi-cluster promotion (skipped: no prod cluster)"
  echo "skip: no prod cluster (see docs/learn/multi-cluster.md)"
  exit 0
fi
PROD_KUBE="${PROD_KUBECONFIG:-$HOME/.kube/k3d-openchoreo-prod.yaml}"
if [ ! -f "$PROD_KUBE" ]; then
  echo "FAIL: prod kubeconfig $PROD_KUBE not found"
  exit 1
fi
plane=$(kubectl get environment production -n default \
  -o jsonpath='{.spec.dataPlaneRef.name}' 2>/dev/null || true)
if [ "$plane" != "prod" ]; then
  echo "FAIL: environment/production is on data plane '${plane:-}', want 'prod' (run scripts/move-production-env.sh)"
  exit 1
fi
conn=$(kubectl get clusterdataplane prod \
  -o jsonpath='{.status.agentConnection.connected}' 2>/dev/null || true)
if [ "$conn" != "true" ]; then
  echo "FAIL: clusterdataplane/prod connected='${conn:-}'"
  exit 1
fi
echo "ok: prod cluster up, kubeconfig present, environment on 'prod', plane connected"

PROD=(kubectl --kubeconfig "$PROD_KUBE")

# b. Promote hello: development binding exists and is Ready (tests 05/06
# guarantee it, re-apply so this test is self-contained), then the same
# production ReleaseBinding as test 06.
kubectl apply -f platform/samples/hello/component.yaml
kubectl apply -f platform/samples/hello/workload.yaml
deadline=$((SECONDS + 180))
ready=""
while [ "$SECONDS" -lt "$deadline" ]; do
  ready=$(kubectl get releasebinding hello-development -n default \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  sleep 5
done
if [ "$ready" != "True" ]; then
  echo "FAIL: hello-development not Ready within 180s (last status: '${ready:-}')"
  exit 1
fi
release_name=$(kubectl get releasebinding hello-development -n default \
  -o jsonpath='{.spec.releaseName}')
if [ -z "$release_name" ]; then
  echo "FAIL: hello-development has no .spec.releaseName"
  exit 1
fi
echo "ok: hello-development Ready, releaseName=$release_name"

sed "s/__RELEASE_NAME__/${release_name}/" \
  platform/samples/hello/releasebinding-staging.yaml.tmpl | kubectl apply -f -

kubectl apply -f - <<EOF
apiVersion: openchoreo.dev/v1alpha1
kind: ReleaseBinding
metadata:
  name: hello-production
  namespace: default
spec:
  owner:
    componentName: hello
    projectName: default
  environment: production
  releaseName: ${release_name}
  state: Active
EOF

echo "waiting for releasebinding/hello-production to be Ready..."
deadline=$((SECONDS + 180))
ready=""
while [ "$SECONDS" -lt "$deadline" ]; do
  ready=$(kubectl get releasebinding hello-production -n default \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  sleep 5
done
if [ "$ready" != "True" ]; then
  echo "FAIL: hello-production not Ready within 180s (last status: '${ready:-}')"
  kubectl get releasebinding hello-production -n default -o yaml 2>/dev/null | tail -20 || true
  exit 1
fi
echo "ok: hello-production is Ready"

# c. The production Deployment runs on the PROD cluster (readyReplicas >= 1).
# Query by label; the namespace is dp-<...> and must never be hard-coded.
deploy_ready=""
deadline=$((SECONDS + 120))
while [ "$SECONDS" -lt "$deadline" ]; do
  deploy_ready=$("${PROD[@]}" get deploy -A \
    -l openchoreo.dev/component=hello,openchoreo.dev/environment=production -o json 2>/dev/null \
    | jq -r '[.items[] | select((.status.readyReplicas // 0) >= 1)][0] | .metadata.namespace // ""' || true)
  [ -n "$deploy_ready" ] && break
  sleep 5
done
if [ -z "$deploy_ready" ]; then
  echo "FAIL: no hello production Deployment with readyReplicas >= 1 on the prod cluster within 120s"
  exit 1
fi
echo "ok: hello production Deployment running on the prod cluster (ns $deploy_ready)"

# d. The first cluster has NO production hello Deployment (it moved), and the
# development one is still there.
first_prod=$(kubectl get deploy -A \
  -l openchoreo.dev/component=hello,openchoreo.dev/environment=production -o json 2>/dev/null \
  | jq -r '.items | length')
if [ "$first_prod" != "0" ]; then
  echo "FAIL: first cluster still has $first_prod hello production Deployment(s); want 0"
  exit 1
fi
echo "ok: first cluster has no hello production Deployment"

first_dev=$(kubectl get deploy -A \
  -l openchoreo.dev/component=hello,openchoreo.dev/environment=development -o json 2>/dev/null \
  | jq -r '.items | length')
if [ "$first_dev" -lt 1 ]; then
  echo "FAIL: no hello development Deployment on the first cluster"
  exit 1
fi
echo "ok: hello development Deployment still on the first cluster"

# e. The production HTTPRoute + gateway live on the prod cluster. Host
# hostname starts with "production"; port 19081 is the host port mapped to
# the prod gateway's 19080 (platform/multicluster/config-prod.yaml);
# *.localhost resolves to 127.0.0.1.
route_host=""
route_path=""
deadline=$((SECONDS + 60))
while [ "$SECONDS" -lt "$deadline" ]; do
  route=$("${PROD[@]}" get httproute -A -l openchoreo.dev/component=hello -o json 2>/dev/null \
    | jq -r '[.items[] | select(.spec.hostnames[0] // "" | startswith("production"))][0]
        | "\(.spec.hostnames[0] // "")\t\(.spec.rules[0].matches[0].path.value // "")"' || true)
  route_host=$(printf '%s\n' "$route" | cut -f1)
  route_path=$(printf '%s\n' "$route" | cut -f2)
  [ -n "$route_host" ] && break
  sleep 5
done
if [ -z "$route_host" ]; then
  echo "FAIL: no production HTTPRoute on the prod cluster within 60s"
  exit 1
fi
echo "ok: prod route provisioned: ${route_host}${route_path}"

url="http://${route_host}:19081${route_path}/greeter/greet"
echo "curl $url"
code=$(curl -s -o /tmp/.26-body -w "%{http_code}" --retry 5 --retry-delay 2 "$url" || true)
body=$(head -c 80 /tmp/.26-body 2>/dev/null || true)
rm -f /tmp/.26-body
if [ "$code" != "200" ]; then
  echo "FAIL: expected HTTP 200 from $url, got $code (body: $body)"
  exit 1
fi
echo "ok: production endpoint HTTP 200 via 19081, body: $body"