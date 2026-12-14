#!/bin/bash
# Logs and metrics of a sample service, queried through the
# ObservabilityPlane (observer) API.
#
# Flow:
#   1. Make sure the sample Component `built` is deployed (delegates to
#      test 08, which delegates to 07 for a cold build). `built` is used
#      instead of `hello` because the greeter image behind `hello` only
#      logs its startup line; `built` logs one "greeted" line per request
#      (measured 2026-12-11: hello 3 requests -> 0 new lines,
#      built 3 requests -> 3 greeted lines). See docs/learn/observability-plane.md.
#   2. Obtain an admin token exactly like 02-smoke.sh (self-contained copy).
#   3. Resolve the gateway endpoint from the ReleaseBinding and send a few
#      requests through it.
#   4. Poll the observer API for at least one log line and for cpu/memory
#      metric points. Both query windows start at this test's own start
#      time (T0), so points from earlier runs cannot mask a broken pipeline.
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="logs and metrics ingested into the ObservabilityPlane"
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

OBS=http://observer.openchoreo.localhost:11080
THUNDER=http://thunder.openchoreo.localhost:8080
CLIENT_ID=openchoreo-backstage-client
CLIENT_SECRET=backstage-portal-secret
REDIRECT=http://openchoreo.localhost:8080/api/auth/openchoreo-auth/handler/frame
ADMIN_USER=admin@openchoreo.dev
ADMIN_PASS='Admin@123'

COMPONENT=built
ENV=development
RB=built-development

T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
echo "ok: test start time T0=$T0"

# 1. Sample service deployed and reachable (idempotent).
ACC_CHILD=1 bash tests/acceptance/08-deploy-built-image.sh

# 2. Admin token via the Thunder OAuth flow (copied from 02-smoke.sh).
loc=$(curl -s -o /dev/null -w '%{redirect_url}' --max-time 10 -G "$THUNDER/oauth2/authorize" \
  --data-urlencode "client_id=$CLIENT_ID" --data-urlencode response_type=code \
  --data-urlencode "redirect_uri=$REDIRECT" --data-urlencode scope=openid \
  --data-urlencode state=logs-metrics)
exec_id=$(printf '%s' "$loc" | sed -n 's/.*executionId=\([^&]*\).*/\1/p')
[ -n "$exec_id" ] || { echo "FAIL: no executionId in authorize redirect: $loc"; exit 1; }

flow_post() { curl -s --max-time 10 -X POST "$THUNDER/flow/execute" -H 'Content-Type: application/json' -d "$1"; }
view=$(flow_post "$(jq -n --arg e "$exec_id" '{executionId:$e}')")
action=$(printf '%s' "$view" | jq -r '[.data.actions[]? | select(.nextNode=="credentials_auth") | .ref][0] // empty')
[ -n "$action" ] || { echo "FAIL: no credentials action in login view: $(printf '%s' "$view" | head -c 300)"; exit 1; }
chal=$(printf '%s' "$view" | jq -r '.challengeToken // empty')
flow=$(flow_post "$(jq -n --arg e "$exec_id" --arg a "$action" --arg c "$chal" --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" \
  '{executionId:$e,action:$a,challengeToken:$c,inputs:{username:$u,password:$p}}')")
assertion=$(printf '%s' "$flow" | jq -r '.assertion // empty' 2>/dev/null)
code=
if [ -n "$assertion" ]; then
  auth_id=$(printf '%s' "$loc" | sed -n 's/.*authId=\([^&]*\).*/\1/p')
  cb=$(curl -s --max-time 10 -X POST "$THUNDER/oauth2/auth/callback" -H 'Content-Type: application/json' \
    -d "$(jq -n --arg a "$auth_id" --arg s "$assertion" '{authId:$a,assertion:$s}')")
  code=$(printf '%s' "$cb" | jq -r '.. | strings | select(test("[?&]code="))' 2>/dev/null | head -1 | sed -n 's/.*[?&]code=\([^&]*\).*/\1/p')
fi
[ -n "$code" ] || { echo "FAIL: no authorization code from flow"; exit 1; }
tok=$(curl -s --max-time 10 -X POST "$THUNDER/oauth2/token" \
  --data-urlencode grant_type=authorization_code --data-urlencode "code=$code" \
  --data-urlencode "redirect_uri=$REDIRECT" --data-urlencode "client_id=$CLIENT_ID" \
  --data-urlencode "client_secret=$CLIENT_SECRET" | jq -r '.access_token // empty')
[ -n "$tok" ] || { echo "FAIL: token endpoint returned no access_token"; exit 1; }
echo "ok: admin token obtained (${#tok} chars)"
AUTH="Authorization: Bearer $tok"

# Observer healthy?
obs_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$OBS/health" || true)
[ "$obs_code" = "200" ] || { echo "FAIL: observer /health returned $obs_code"; exit 1; }
echo "ok: observer /health -> 200"

# 3. Resolve the gateway endpoint from the ReleaseBinding and send requests.
endpoint_json=$(kubectl get releasebinding "$RB" -n default \
  -o json | jq -c '[.status.endpoints[]? | select(.externalURLs.http != null)][0] // empty')
[ -n "$endpoint_json" ] || { echo "FAIL: releasebinding/$RB has no HTTP endpoint"; exit 1; }
host=$(printf '%s' "$endpoint_json" | jq -r '.externalURLs.http.host')
port=$(printf '%s' "$endpoint_json" | jq -r '.externalURLs.http.port')
path=$(printf '%s' "$endpoint_json" | jq -r '.externalURLs.http.path')
url="http://${host}:${port}${path}/greeter/greet"
echo "ok: generating 3 requests via $url"
for i in 1 2 3; do
  req_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url" || true)
  [ "$req_code" = "200" ] || { echo "FAIL: request $i to $url returned $req_code"; exit 1; }
done
echo "ok: 3 requests returned HTTP 200"

# 4. Poll the observer API for logs and metrics. Windows start at T0.
poll_until() { # deadline_seconds, jq-filter-expr, api-path, jq-body-builder
  local deadline=$((SECONDS + $1)) filter="$2" api="$3" builder="$4" resp out
  while [ "$SECONDS" -lt "$deadline" ]; do
    resp=$(curl -s --max-time 15 -X POST "$OBS$api" -H "$AUTH" -H 'Content-Type: application/json' \
      -d "$(jq -n --arg s "$T0" --arg e "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$builder")" || true)
    out=$(printf '%s' "$resp" | jq -r "$filter" 2>/dev/null || true)
    [ "$out" = "true" ] && { printf '%s' "$resp"; return 0; }
    sleep 10
  done
  return 1
}

# Logs: at least one line for the component since T0.
echo "polling logs (window $T0 .. now, up to 300s)..."
logs_resp=$(poll_until 300 '.logs | length > 0' /api/v1/logs/query \
  '{startTime:$s,endTime:$e,limit:5,searchScope:{namespace:"default",project:"default",component:"'$COMPONENT'",environment:"'$ENV'"}}') || {
    echo "FAIL: no log lines for $COMPONENT since $T0 within 300s"
    echo "last response: $(printf '%s' "$logs_resp" | head -c 300)"
    exit 1
  }
echo "ok: logs found: $(printf '%s' "$logs_resp" | jq -r '"total=\(.total) first=\(.logs[0].timestamp) log=\(.logs[0].log[0:100])"')"

# Metrics: cpu and memory usage points since T0. Scrapes land every few
# minutes, so allow up to 10 min after T0.
echo "polling metrics (window $T0 .. now, up to 600s)..."
metrics_resp=$(poll_until 600 '(.cpuUsage | length) > 0 and (.memoryUsage | length) > 0' /api/v1/metrics/query \
  '{startTime:$s,endTime:$e,metric:"resource",searchScope:{namespace:"default",project:"default",component:"'$COMPONENT'",environment:"'$ENV'"}}') || {
    echo "FAIL: no cpu/memory metric points for $COMPONENT since $T0 within 600s"
    echo "last response: $(printf '%s' "$metrics_resp" | head -c 300)"
    exit 1
  }
echo "ok: metrics found: $(printf '%s' "$metrics_resp" | jq -r '"cpu=\(.cpuUsage|length) mem=\(.memoryUsage|length) firstCpuTs=\(.cpuUsage[0].timestamp) lastCpuTs=\(.cpuUsage[-1].timestamp)"')"