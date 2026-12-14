#!/bin/bash
# Promotion to production: promote the hello Component to the
# production environment via a ReleaseBinding that pins the IDENTICAL
# ComponentRelease as staging (releaseName read from hello-staging, which
# itself pins hello-development). Checks:
#   1. hello-production references the same ComponentRelease as hello-staging
#      (names match).
#   2. The production workload binding reaches the Ready condition.
# Idempotent: kubectl apply everywhere; re-runs pass on a cluster that
# already has hello. See docs/learn/promotion.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="hello promoted to production (same release, Ready)"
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

# 1. Ensure the sample Component + Workload exist (same manifests as test 04).
kubectl apply -f platform/samples/hello/component.yaml
kubectl apply -f platform/samples/hello/workload.yaml

# 2. Wait for the development binding to be Ready and read its releaseName.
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

# 3. Ensure the staging binding pins the same release (test 05 already did
# this; re-apply here so this test is self-contained).
sed "s/__RELEASE_NAME__/${release_name}/" \
  platform/samples/hello/releasebinding-staging.yaml.tmpl | kubectl apply -f -

# 4. Apply the production ReleaseBinding pinning the same ComponentRelease.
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

# 5. Wait for the production binding (= workload) to be Ready.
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

# 6. Check 1: production pins the identical ComponentRelease as staging.
prod_release=$(kubectl get releasebinding hello-production -n default \
  -o jsonpath='{.spec.releaseName}')
staging_release=$(kubectl get releasebinding hello-staging -n default \
  -o jsonpath='{.spec.releaseName}')
if [ "$prod_release" != "$staging_release" ]; then
  echo "FAIL: releaseName mismatch: production=$prod_release staging=$staging_release"
  exit 1
fi
if [ "$prod_release" != "$release_name" ]; then
  echo "FAIL: production releaseName $prod_release != development releaseName $release_name"
  exit 1
fi
echo "ok: hello-production pins the same ComponentRelease as hello-staging ($prod_release)"