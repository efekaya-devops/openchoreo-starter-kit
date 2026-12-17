#!/bin/bash
# Console golden paths: scaffolder tasks - not kubectl apply -
# create a worker, a cronjob and a web-frontend from the Create page
# templates, and the console titles of our templates start with
# "Golden path: " (annotation openchoreo.dev/display-name on the
# ComponentType). Checks per type: component type, ReleaseBinding Ready,
# a Running pod (worker, web-frontend) or a CronJob (cronjob). Then the
# template titles from the catalog (polled up to 330 s, the catalog
# syncs every 5 min). See docs/learn/self-service.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

WHAT="console scaffolder creates worker, cronjob, web-frontend; titles start with 'Golden path: '"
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
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }

TYPES="worker cronjob web-frontend"
cleanup() {
  local t
  for t in $TYPES; do
    kubectl delete component "ss-$t" -n default --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
    kubectl delete workload "ss-$t-workload" -n default --ignore-not-found >/dev/null 2>&1 || true
  done
  return 0
}

# Start clean.
cleanup

# Make sure the ComponentTypes carry the display names (idempotent).
kubectl apply -f platform/golden-paths/ >/dev/null

source tests/lib/console.sh
console_login || { echo "FAIL: console_login did not produce both tokens"; exit 1; }
echo "ok: console_login exported CONSOLE_TOKEN and OC_TOKEN"

IMAGE=ghcr.io/openchoreo/samples/greeter-service:latest
for t in $TYPES; do
  case "$t" in
    web-frontend) endpoints='{"http":{"type":"HTTP","port":9090,"visibility":["external"]}}'
                  # readiness probe default is / on 8080; the greeter answers on 9090
                  ctdp='{"health":{"path":"/greeter/greet","port":9090}}' ;;
    *)            endpoints='{}'; ctdp='{}' ;;
  esac
  values=$(jq -n --arg n "ss-$t" --arg i "$IMAGE" --argjson ep "$endpoints" --argjson cp "$ctdp" '{
    project_namespace: {namespace_name: "default", project_name: "default"},
    component_name: $n,
    buildAndDeploy: {deploymentSource: "deploy-from-image", containerImage: $i, autoDeploy: true},
    workloadDetails: {ctdParameters: $cp, endpoints: $ep, envVars: [], fileMounts: [], traits: []}
  }')
  console_run "template:default/template-$t" "$values" \
    || { echo "FAIL: scaffolder task for $t did not complete"; exit 1; }
  echo "ok: scaffolder task for ss-$t completed"
done

expect_type() {
  case "$1" in
    worker) echo deployment/worker ;;
    cronjob) echo cronjob/cronjob ;;
    web-frontend) echo deployment/web-frontend ;;
  esac
}

for t in $TYPES; do
  c="ss-$t"
  ct=$(kubectl get component "$c" -n default -o jsonpath='{.spec.componentType.name}')
  want=$(expect_type "$t")
  [ "$ct" = "$want" ] || { echo "FAIL: $c componentType.name is '$ct', expected $want"; exit 1; }
  echo "ok: $c type is $want"
done

for t in $TYPES; do
  c="ss-$t"
  kubectl wait "releasebinding/$c-development" -n default --for=condition=Ready --timeout=180s >/dev/null \
    || { echo "FAIL: releasebinding $c-development not Ready"; exit 1; }
  echo "ok: releasebinding $c-development is Ready"

  if [ "$t" = "cronjob" ]; then
    n=0; deadline=$((SECONDS + 60))
    while [ "$SECONDS" -lt "$deadline" ]; do
      n=$(kubectl get cronjob -A -l "openchoreo.dev/component=$c" -o json | jq '.items|length')
      [ "$n" -ge 1 ] && break
      sleep 3
    done
    [ "$n" -ge 1 ] || { echo "FAIL: no CronJob for $c in the data plane"; exit 1; }
    echo "ok: CronJob for $c exists"
  else
    phase=""; deadline=$((SECONDS + 120))
    while [ "$SECONDS" -lt "$deadline" ]; do
      phase=$(kubectl get pod -A -l "openchoreo.dev/component=$c" -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)
      [ "$phase" = "Running" ] && break
      sleep 3
    done
    [ "$phase" = "Running" ] || { echo "FAIL: no Running pod for $c (phase '${phase:-none}')"; exit 1; }
    echo "ok: pod for $c is Running"
  fi
done

# Titles: the catalog refreshes every 5 min, so poll up to 330 s.
for t in $TYPES; do
  title=""; deadline=$((SECONDS + 330))
  while [ "$SECONDS" -lt "$deadline" ]; do
    title=$(curl -s -H "Authorization: Bearer $CONSOLE_TOKEN" \
      "$CONSOLE_URL/api/catalog/entities/by-name/template/default/template-$t" | jq -r '.metadata.title // empty' 2>/dev/null || true)
    case "$title" in "Golden path: "*) break ;; esac
    sleep 10
  done
  case "$title" in
    "Golden path: "*) echo "ok: template-$t title is '$title'" ;;
    *) echo "FAIL: template-$t title is '${title:-<none>}', expected prefix 'Golden path: '"; exit 1 ;;
  esac
done
