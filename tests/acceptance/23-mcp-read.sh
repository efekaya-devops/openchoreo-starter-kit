#!/bin/bash
# An agent can reach the control-plane MCP server with a token and read:
# tools/list contains list_components, list_components returns hello, and a
# request without a token gets 401. Read tools only. See docs/learn/agent-mcp.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="agent reads components over MCP (list_components)"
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

THUNDER=http://thunder.openchoreo.localhost:8080
MCP=http://api.openchoreo.localhost:8080/mcp
# Upstream dev client (bound to admin here): this test only calls read tools.
CLIENT_ID=${MCP_CLIENT_ID:-service_mcp_client}
CLIENT_SECRET=${MCP_CLIENT_SECRET:-service_mcp_client_secret}

for c in kubectl curl jq; do command -v "$c" >/dev/null || { echo "FAIL: $c required"; exit 1; }; done

# a. A component to list (same sample as test 04).
kubectl apply -f platform/samples/hello/component.yaml -f platform/samples/hello/workload.yaml >/dev/null

# b. Token (client_credentials; never written to disk).
tok=$(curl -s --max-time 10 -X POST "$THUNDER/oauth2/token" -u "$CLIENT_ID:$CLIENT_SECRET" \
  -d grant_type=client_credentials --data-urlencode "resource=$MCP" | jq -r '.access_token // empty')
[ -n "$tok" ] || { echo "FAIL: no access_token from $THUNDER/oauth2/token"; exit 1; }
echo "ok: token obtained (${#tok} chars)"

# The server answers with Server-Sent Events: take the JSON after "data: ".
mcp() { # json-rpc body -> JSON-RPC response
  curl -s --max-time 20 -X POST "$MCP" -H "Authorization: Bearer $tok" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d "$1" | sed -n 's/^data: //p' | head -1
}

# c. tools/list contains list_components.
tools=$(mcp '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')
printf '%s' "$tools" | jq -e '[.result.tools[].name] | index("list_components")' >/dev/null \
  || { echo "FAIL: tools/list has no list_components: $(printf '%s' "$tools" | head -c 300)"; exit 1; }
echo "ok: tools/list contains list_components ($(printf '%s' "$tools" | jq '.result.tools|length') tools)"

# d. list_components returns hello (the Component may take a moment to be listed).
found=""
deadline=$((SECONDS + 60))
while [ "$SECONDS" -lt "$deadline" ]; do
  res=$(mcp '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_components","arguments":{"namespace_name":"default","project_name":"default"}}}')
  found=$(printf '%s' "$res" | jq -r '[.result.structuredContent.components[]?.name] | index("hello") // empty' 2>/dev/null || true)
  [ -n "$found" ] && break
  sleep 3
done
[ -n "$found" ] || { echo "FAIL: list_components did not list hello: $(printf '%s' "$res" | head -c 300)"; exit 1; }
echo "ok: list_components lists hello"

# e. No token, no access.
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST "$MCP" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":3,"method":"tools/list"}')
[ "$code" = "401" ] || { echo "FAIL: request without token got HTTP $code, expected 401"; exit 1; }
echo "ok: request without a token gets 401"

# f. A token requested without `resource`, sent without an Accept header, also works.
tok2=$(curl -s --max-time 10 -X POST "$THUNDER/oauth2/token" -u "$CLIENT_ID:$CLIENT_SECRET" \
  -d grant_type=client_credentials | jq -r '.access_token // empty')
[ -n "$tok2" ] || { echo "FAIL: no access_token without resource"; exit 1; }
res=$(curl -s --max-time 20 -X POST "$MCP" -H "Authorization: Bearer $tok2" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":4,"method":"tools/list"}' | sed -n 's/^data: //p' | head -1)
printf '%s' "$res" | jq -e '[.result.tools[].name] | index("list_components")' >/dev/null \
  || { echo "FAIL: token without resource / no Accept header: $(printf '%s' "$res" | head -c 300)"; exit 1; }
echo "ok: token without resource and no Accept header also work"
