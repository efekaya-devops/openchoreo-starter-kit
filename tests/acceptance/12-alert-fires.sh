#!/bin/bash
# one alert that fires.
#
# Flow:
#   1. Create the notification channel the alert-rule trait needs (a rule
#      with no channel cannot render: "A notification channel is mandatory
#      for alert rules"). dev-alerts-webhook is the environment default.
#   2. Disable alert suppression on the observer: duplicates of the same
#      rule within ALERT_SUPPRESSION_WINDOW (1h by default) are suppressed
#      and NOT recorded, so a re-run of this suite would never see a fresh
#      fired alert. Window 0 disables suppression; restart the observer to
#      pick the change up (the env comes from the observer-config ConfigMap).
#   3. Deploy the sample service via test 08 (Component WITHOUT traits).
#   4. Apply platform/observability-alert-rule.yaml — the same Component
#      with the observability-alert-rule ClusterTrait attached. Plain
#      kubectl apply replaces the spec, so this MUST come after test 08.
#   5. Wait for the trait-rendered ObservabilityAlertRule to reach
#      phase=Ready; its name proves the binding to the sample service
#      (<releasebinding>-<release>-<instanceName>). If the rule goes
#      missing, re-apply the trait file: a plain kubectl apply of the
#      Component (e.g. from a concurrent suite run on the same cluster)
#      drops the trait and the controller deletes the rendered rule.
#   6. Obtain an admin token like 02/11 do, send greet requests through
#      the gateway (the greeter logs '"msg":"greeted"' per request), and
#      poll the observer alerts/query API. A log alert with window 5m and
#      interval 1m fires after one matching line, but evaluation adds
#      delay, so allow up to 7 minutes. Presence in the alerts list IS
#      the fired state — the API has no separate status field. The poll
#      re-applies the trait and re-sends traffic if the rule vanishes
#      mid-flight, for the same reason.
#
# See docs/learn/observability-alerts.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="alert rule fires after matching traffic"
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

RB=built-development
ENV=development
INSTANCE=built-greeted-log-alert

# 1. Notification channel (idempotent). Mandatory for alert rules. The
#    webhook URL is a loopback address the observer refuses to dial (SSRF
#    protection), so delivery fails — that does NOT affect firing: the
#    alert is still recorded and queryable (measured 2026-12-11).
kubectl apply -f - <<'EOF'
apiVersion: openchoreo.dev/v1alpha1
kind: ObservabilityAlertsNotificationChannel
metadata:
  name: dev-alerts-webhook
  namespace: default
spec:
  environment: development
  type: webhook
  isEnvDefault: true
  webhookConfig:
    url: http://127.0.0.1:9999/openchoreo-alerts
EOF

# 2. Turn off alert suppression so every match is recorded (idempotent).
#    The observer suppresses duplicate alerts for the same rule within
#    ALERT_SUPPRESSION_WINDOW (1h by default, per the observer-config
#    ConfigMap) and does not record them at all; entries live in a
#    SQLite store on the observer-alerts-data PVC, so they outlive
#    restarts. A window of 0 disables the check entirely. Restart the
#    observer to pick the change up BEFORE the rule is (re)registered.
OBS_NS=openchoreo-observability-plane
window=$(kubectl get cm observer-config -n "$OBS_NS" -o json | jq -r '.data.ALERT_SUPPRESSION_WINDOW // ""')
if [ "$window" != "0" ]; then
  echo "patching ALERT_SUPPRESSION_WINDOW '${window:-<unset>}' -> 0, restarting observer..."
  kubectl patch cm observer-config -n "$OBS_NS" --type merge -p '{"data":{"ALERT_SUPPRESSION_WINDOW":"0"}}'
  kubectl rollout restart deploy/observer -n "$OBS_NS"
  kubectl rollout status deploy/observer -n "$OBS_NS" --timeout=180s
fi
echo "ok: alert suppression disabled"

# 3. Sample service deployed and reachable (idempotent, cold build ~7 min).
ACC_CHILD=1 bash tests/acceptance/08-deploy-built-image.sh

# 4. T0 starts here, BEFORE the trait is applied: the rule is evaluated
#    against the log window as soon as it is registered, so the alert that
#    fires (from test 08's own curl and the traffic below) timestamps at
#    rule-creation time. A window starting after that would miss it.
T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
echo "ok: query window starts at T0=$T0"

# The same Component with the alert trait attached.
kubectl apply -f platform/observability-alert-rule.yaml

# 5. The trait renders an ObservabilityAlertRule named
#    <releasebinding>-<releaseHash>-<instanceName> in the observability
#    data-plane namespace; wait for phase=Ready. The controller renders
#    the rule within seconds of the apply, so a rule that stays missing
#    for 60s means the trait was dropped again (concurrent plain apply) —
#    re-apply, up to 3 times.
echo "waiting for the alert rule rendered by the $INSTANCE trait..."
deadline=$((SECONDS + 300))
rule_name="" rule_ns="" phase=""
last_apply=$SECONDS
reapplies=0
while [ "$SECONDS" -lt "$deadline" ]; do
  rule_json=$(kubectl get observabilityalertrule -A -o json 2>/dev/null \
    | jq -c '[.items[] | select(.metadata.name | endswith("-'$INSTANCE'"))][0] // empty' || true)
  if [ -n "$rule_json" ]; then
    rule_name=$(printf '%s' "$rule_json" | jq -r '.metadata.name')
    rule_ns=$(printf '%s' "$rule_json" | jq -r '.metadata.namespace')
    phase=$(printf '%s' "$rule_json" | jq -r '.status.phase // empty')
    [ "$phase" = "Ready" ] && break
  elif [ $((SECONDS - last_apply)) -ge 60 ] && [ "$reapplies" -lt 3 ]; then
    reapplies=$((reapplies + 1))
    last_apply=$SECONDS
    echo "rule still missing after 60s — re-applying the trait (attempt $reapplies)..."
    kubectl apply -f platform/observability-alert-rule.yaml
  fi
  sleep 10
done
if [ "$phase" != "Ready" ]; then
  echo "FAIL: alert rule phase='${phase:-<none>}' (rule: '${rule_name:-<none>}') within 300s"
  printf '%s\n' "$rule_json" | jq -c '{phase: .status.phase, message: .status.message}' 2>/dev/null || true
  exit 1
fi
case "$rule_name" in
  "$RB"-*) echo "ok: rule $rule_name (ns $rule_ns) is Ready and bound to $RB" ;;
  *) echo "FAIL: rule name '$rule_name' does not start with '$RB-'"; exit 1 ;;
esac
cond=$(printf '%s' "$rule_json" | jq -c '{source: .spec.source, condition: .spec.condition, severity: .spec.severity}')
echo "ok: rule condition: $cond"

# 6. Admin token via the Thunder OAuth flow (copied from 11-logs-metrics.sh).
loc=$(curl -s -o /dev/null -w '%{redirect_url}' --max-time 10 -G "$THUNDER/oauth2/authorize" \
  --data-urlencode "client_id=$CLIENT_ID" --data-urlencode response_type=code \
  --data-urlencode "redirect_uri=$REDIRECT" --data-urlencode scope=openid \
  --data-urlencode state=alert-fires)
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

# Trigger the condition: greet requests through the gateway. The greeter
# logs '"msg":"greeted"' per request, matching the rule's log query.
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

# Poll the alerts API. A fired alert = an entry in .alerts for our rule.
# interval is 1m and the window 5m; allow up to 420s after T0. If the rule
# vanishes mid-poll (concurrent plain apply of the Component), re-apply the
# trait and re-send the traffic: the re-registered rule is evaluated
# immediately against the trailing 5m log window, which the fresh requests
# keep warm. Match on the rule-name suffix, not the exact name, in case a
# re-render changes the release-hash segment.
echo "polling alerts/query (window $T0 .. now, up to 420s)..."
deadline=$((SECONDS + 420))
alerts_resp=""
last_apply=$SECONDS
reapplies=0
while [ "$SECONDS" -lt "$deadline" ]; do
  rule_json=$(kubectl get observabilityalertrule -A -o json 2>/dev/null \
    | jq -c '[.items[] | select(.metadata.name | endswith("-'$INSTANCE'"))][0] // empty' || true)
  if [ -z "$rule_json" ]; then
    if [ "$reapplies" -lt 3 ] && [ $((SECONDS - last_apply)) -ge 30 ]; then
      reapplies=$((reapplies + 1))
      last_apply=$SECONDS
      echo "rule $rule_name vanished mid-poll — re-applying the trait and re-sending traffic (attempt $reapplies)..."
      kubectl apply -f platform/observability-alert-rule.yaml
      for i in 1 2 3; do
        curl -s -o /dev/null --max-time 10 "$url" || true
      done
    fi
    sleep 15
    continue
  fi
  alerts_resp=$(curl -s --max-time 15 -X POST "$OBS/api/v1alpha1/alerts/query" \
    -H "$AUTH" -H 'Content-Type: application/json' \
    -d "$(jq -n --arg s "$T0" --arg e "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{startTime:$s,endTime:$e,limit:20,searchScope:{namespace:"default",project:"default",component:"built",environment:"'$ENV'"}}')" || true)
  # The observer stores the BARE instance name in .metadata.alertRule.name
  # (not the full CR name), so match on the suffix without a leading dash.
  fired=$(printf '%s' "$alerts_resp" \
    | jq -c '[.alerts[]? | select(.metadata.alertRule.name | endswith("'$INSTANCE'"))][0] // empty' 2>/dev/null || true)
  if [ -n "$fired" ]; then
    fired_rule=$(printf '%s' "$fired" | jq -r '.metadata.alertRule.name')
    echo "ok: alert fired: $(printf '%s' "$fired" | jq -c '{rule: .metadata.alertRule.name, value: .alertValue, timestamp: .timestamp, channels: .notificationChannels}')"
    exit 0
  fi
  sleep 15
done

echo "FAIL: no fired alert for $rule_name since $T0 within 420s"
echo "last response: $(printf '%s' "$alerts_resp" | head -c 300)"
exit 1