#!/bin/bash
# tests/lib/console.sh - source me. No `set -e` here and no `exit`: the
# sourcing script stays in control. Two functions:
#   console_login                      - log in like the browser does, exports
#                                        CONSOLE_TOKEN (Backstage) and
#                                        OC_TOKEN (OpenChoreo access token).
#   console_run <templateRef> <values> - run a scaffolder template with
#                                        secrets.OPENCHOREO_USER_TOKEN=$OC_TOKEN,
#                                        poll every 3s up to 180s.
# See docs/learn/self-service.md.

CONSOLE_URL=${CONSOLE_URL:-http://openchoreo.localhost:8080}
THUNDER_URL=${THUNDER_URL:-http://thunder.openchoreo.localhost:8080}

console_login() {
  local C="$CONSOLE_URL" T="$THUNDER_URL" J authz loc exec_id auth_id view act ch as cb url html enc tokens
  J=$(mktemp) || { echo "console_login: mktemp failed" >&2; return 1; }

  # Same redirect chain the browser popup walks: console start -> Thunder
  # (the OpenChoreo identity provider) -> flow/execute -> callback -> frame URL.
  authz=$(curl -s -o /dev/null -w '%{redirect_url}' -c "$J" -b "$J" \
    "$C/api/auth/openchoreo-auth/start?scope=openid&origin=$C&flow=popup&env=development")
  loc=$(curl -s -o /dev/null -w '%{redirect_url}' "$authz")
  exec_id=$(sed -n 's/.*executionId=\([^&]*\).*/\1/p' <<<"$loc")
  auth_id=$(sed -n 's/.*authId=\([^&]*\).*/\1/p' <<<"$loc")

  _console_flow() { curl -s -X POST "$T/flow/execute" -H 'Content-Type: application/json' -d "$1"; }
  view=$(_console_flow "$(jq -n --arg e "$exec_id" '{executionId:$e}')")
  act=$(jq -r '[.data.actions[]?|select(.nextNode=="credentials_auth")|.ref][0]' <<<"$view")
  ch=$(jq -r '.challengeToken//""' <<<"$view")
  as=$(_console_flow "$(jq -n --arg e "$exec_id" --arg a "$act" --arg c "$ch" \
    '{executionId:$e,action:$a,challengeToken:$c,inputs:{username:"admin@openchoreo.dev",password:"Admin@123"}}')" | jq -r .assertion)
  cb=$(curl -s -X POST "$T/oauth2/auth/callback" -H 'Content-Type: application/json' \
    -d "$(jq -n --arg a "$auth_id" --arg s "$as" '{authId:$a,assertion:$s}')")
  url=$(jq -r '.. | strings | select(test("handler/frame"))' <<<"$cb" | head -1)
  html=$(curl -s -c "$J" -b "$J" "$url")
  rm -f "$J"

  enc=$(sed -n "s/.*decodeURIComponent('\\([^']*\\)').*/\\1/p" <<<"$html" | head -1)
  tokens=$(python3 -c 'import sys,urllib.parse,json;r=json.loads(urllib.parse.unquote(sys.argv[1]))["response"];print(r["backstageIdentity"]["token"], r["providerInfo"]["accessToken"])' "$enc")
  CONSOLE_TOKEN=$(cut -d' ' -f1 <<<"$tokens")
  OC_TOKEN=$(cut -d' ' -f2 <<<"$tokens")
  export CONSOLE_TOKEN OC_TOKEN
  if [ -z "$CONSOLE_TOKEN" ] || [ -z "$OC_TOKEN" ]; then
    echo "console_login: login did not yield both tokens (CONSOLE_TOKEN='${CONSOLE_TOKEN:0:8}...' OC_TOKEN='${OC_TOKEN:0:8}...')" >&2
    return 1
  fi
  return 0
}

# console_run <templateRef> <values-json>
console_run() {
  local template_ref="$1" values="$2"
  local resp id status
  resp=$(curl -s -X POST "$CONSOLE_URL/api/scaffolder/v2/tasks" \
    -H "Authorization: Bearer $CONSOLE_TOKEN" \
    -H 'Content-Type: application/json' \
    -d "$(jq -n --arg t "$template_ref" --argjson v "$values" --arg s "$OC_TOKEN" \
          '{templateRef:$t, values:$v, secrets:{OPENCHOREO_USER_TOKEN:$s}}')")
  id=$(jq -r '.id // empty' <<<"$resp")
  if [ -z "$id" ]; then
    echo "console_run: task creation failed: $resp" >&2
    return 1
  fi
  echo "ok: scaffolder task $id created for $template_ref"

  status=""
  local deadline=$((SECONDS + 180))
  while [ "$SECONDS" -lt "$deadline" ]; do
    sleep 3
    status=$(curl -s -H "Authorization: Bearer $CONSOLE_TOKEN" \
      "$CONSOLE_URL/api/scaffolder/v2/tasks/$id" | jq -r '.status // empty')
    if [ "$status" = "completed" ] || [ "$status" = "failed" ]; then break; fi
  done
  echo "console_run: task $id final status: ${status:-unknown (180s timeout)}"

  if [ "$status" = "failed" ]; then
    curl -s -H "Authorization: Bearer $CONSOLE_TOKEN" \
      "$CONSOLE_URL/api/scaffolder/v2/tasks/$id/events" \
      | jq -r '.[] | select(.type=="log") | .body.message' 2>/dev/null | tail -5 >&2
    return 1
  fi
  if [ "$status" = "completed" ]; then return 0; fi
  return 1
}
