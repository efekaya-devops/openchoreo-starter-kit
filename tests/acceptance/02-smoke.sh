#!/bin/bash
# Console and API reachable; default admin can log in and obtain a token.
# Flow (see docs/learn/auth.md): /oauth2/authorize -> executionId -> /flow/execute
# with username/password -> authorization code -> /oauth2/token.
set -euo pipefail

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="console, API and admin login work"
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

CONSOLE=http://openchoreo.localhost:8080
API=http://api.openchoreo.localhost:8080/health
THUNDER=http://thunder.openchoreo.localhost:8080
CLIENT_ID=openchoreo-backstage-client
CLIENT_SECRET=backstage-portal-secret
REDIRECT=http://openchoreo.localhost:8080/api/auth/openchoreo-auth/handler/frame
ADMIN_USER=admin@openchoreo.dev
ADMIN_PASS='Admin@123'

command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }

wait_http() { # name url
  local code=000 i
  for i in $(seq 1 30); do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$2" || true)
    case "$code" in 2*|3*) echo "ok: $1 -> $code"; return 0 ;; esac
    sleep 2
  done
  echo "FAIL: $1 ($2) returned $code"
  return 1
}

wait_http console "$CONSOLE"
wait_http api "$API"

# 1. Start an authorization request; Thunder redirects to the login gate with an executionId.
loc=$(curl -s -o /dev/null -w '%{redirect_url}' --max-time 10 -G "$THUNDER/oauth2/authorize" \
  --data-urlencode "client_id=$CLIENT_ID" --data-urlencode response_type=code \
  --data-urlencode "redirect_uri=$REDIRECT" --data-urlencode scope=openid \
  --data-urlencode state=smoke)
exec_id=$(printf '%s' "$loc" | sed -n 's/.*executionId=\([^&]*\).*/\1/p')
[ -n "$exec_id" ] || { echo "FAIL: no executionId in authorize redirect: $loc"; exit 1; }

# 2. Submit the admin credentials to the flow engine.
flow_post() { curl -s --max-time 10 -X POST "$THUNDER/flow/execute" -H 'Content-Type: application/json' -d "$1"; }
# First call (no inputs) returns the login VIEW and its actions; pick the one leading to credentials_auth.
view=$(flow_post "$(jq -n --arg e "$exec_id" '{executionId:$e}')")
action=$(printf '%s' "$view" | jq -r '[.data.actions[]? | select(.nextNode=="credentials_auth") | .ref][0] // empty')
[ -n "$action" ] || { echo "FAIL: no credentials action in login view: $(printf '%s' "$view" | head -c 300)"; exit 1; }
chal=$(printf '%s' "$view" | jq -r '.challengeToken // empty')
body=$(jq -n --arg e "$exec_id" --arg a "$action" --arg c "$chal" --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" \
  '{executionId:$e,action:$a,challengeToken:$c,inputs:{username:$u,password:$p}}')
flow=$(flow_post "$body")
assertion=$(printf '%s' "$flow" | jq -r '.assertion // empty' 2>/dev/null)
code=
if [ -n "$assertion" ]; then
  # Flow completed: trade the assertion for the redirect carrying the authorization code.
  auth_id=$(printf '%s' "$loc" | sed -n 's/.*authId=\([^&]*\).*/\1/p')
  cb=$(curl -s --max-time 10 -X POST "$THUNDER/oauth2/auth/callback" -H 'Content-Type: application/json' \
    -d "$(jq -n --arg a "$auth_id" --arg s "$assertion" '{authId:$a,assertion:$s}')")
  code=$(printf '%s' "$cb" | jq -r '.. | strings | select(test("[?&]code="))' 2>/dev/null | head -1 | sed -n 's/.*[?&]code=\([^&]*\).*/\1/p')
  [ -n "$code" ] || flow="callback: $cb"
fi
if [ -z "$code" ]; then
  echo "FAIL: no authorization code from flow: $(printf '%s' "$flow" | jq -c 'del(.errorAssertion)' 2>/dev/null | head -c 600)"
  printf '%s' "$flow" | jq -r '.errorAssertion // empty' | cut -d. -f2 | tr '_-' '/+' | { base64 -d 2>/dev/null || true; } | head -c 800; echo
  exit 1
fi

# 3. Exchange the code for an access token.
tok=$(curl -s --max-time 10 -X POST "$THUNDER/oauth2/token" \
  --data-urlencode grant_type=authorization_code --data-urlencode "code=$code" \
  --data-urlencode "redirect_uri=$REDIRECT" --data-urlencode "client_id=$CLIENT_ID" \
  --data-urlencode "client_secret=$CLIENT_SECRET" | jq -r '.access_token // empty')
[ -n "$tok" ] || { echo "FAIL: token endpoint returned no access_token"; exit 1; }
echo "ok: admin token obtained (${#tok} chars)"