#!/bin/bash
# FinOps module: the observer MCP tool query_costs returns costs for namespace default, the REST
# path the console cost page calls returns the same, and the page route answers 200. Skips when
# `make finops` has not been run. See docs/learn/cost-insight.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
WHAT="query_costs returns costs for namespace default and the console cost page answers 200"
acc_finish() {
  local rc="$1"
  if [ "$rc" -eq 0 ]; then
    [ "${ACC_CHILD:-0}" = "1" ] || echo "[PASS] $WHAT"
  else
    echo "[FAIL] $WHAT"
  fi
  exit "$rc"
}
trap 'rc=$?; acc_finish "$rc"' EXIT

if ! kubectl -n openchoreo-observability-plane get deploy opencost >/dev/null 2>&1; then
  WHAT="cost insight (skipped: make finops not run)"
  echo "skip: no opencost deployment (see docs/learn/cost-insight.md)"
  exit 0
fi

THUNDER=http://thunder.openchoreo.localhost:8080
OBSERVER=http://observer.openchoreo.localhost:11080
CONSOLE=http://openchoreo.localhost:8080
MCP=$OBSERVER/mcp
CLIENT_ID=${MCP_CLIENT_ID:-service_mcp_client}
CLIENT_SECRET=${MCP_CLIENT_SECRET:-service_mcp_client_secret}

# a. Token for the observer MCP (never written to disk).
tok=$(curl -s --max-time 10 -X POST "$THUNDER/oauth2/token" -u "$CLIENT_ID:$CLIENT_SECRET" \
  -d grant_type=client_credentials --data-urlencode "resource=$MCP" | jq -r '.access_token // empty')
[ -n "$tok" ] || { echo "FAIL: no access_token from $THUNDER/oauth2/token"; exit 1; }
echo "ok: token obtained"

mcp() { # json-rpc body -> JSON-RPC response
  curl -s --max-time 60 -X POST "$MCP" -H "Authorization: Bearer $tok" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d "$1" | sed -n 's/^data: //p' | head -1
}

# b. tools/list has query_costs.
mcp '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | jq -e '[.result.tools[].name] | index("query_costs")' >/dev/null \
  || { echo "FAIL: observer tools/list has no query_costs"; exit 1; }
echo "ok: tools/list contains query_costs"

# c. query_costs returns items for the last hour. OpenCost needs about 5 min of samples after
# `make finops`, so poll up to 10 min.
start=$(date -u -v-1H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%SZ)
n=0; res=""
for _ in $(seq 60); do
  end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  res=$(mcp '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"query_costs","arguments":{"namespace":"default","environment":"development","start_time":"'"$start"'","end_time":"'"$end"'"}}}')
  n=$(printf '%s' "$res" | jq '.result.structuredContent.items | length' 2>/dev/null || echo 0)
  [ "${n:-0}" -gt 0 ] && break
  sleep 10
done
[ "${n:-0}" -gt 0 ] || { echo "FAIL: query_costs returned no items: $(printf '%s' "$res" | head -c 300)"; exit 1; }
printf '%s' "$res" | jq -e '[.result.structuredContent.items[] | .namespace == "default" and has("cpuCost") and has("memoryCost")] | all' >/dev/null \
  || { echo "FAIL: items are not all namespace default with cpuCost and memoryCost"; exit 1; }
echo "ok: query_costs returned $n component cost records for namespace default"

# d. The REST path the console cost page calls (project scope) returns items too.
rest=$(curl -s --max-time 60 -H "Authorization: Bearer $tok" \
  "$OBSERVER/api/v1alpha1/costs/namespaces/default/environments/development?project=default&startTime=$start&endTime=$end")
[ "$(printf '%s' "$rest" | jq '.items | length' 2>/dev/null || echo 0)" -gt 0 ] \
  || { echo "FAIL: REST costs for project default is empty: $(printf '%s' "$rest" | head -c 300)"; exit 1; }
echo "ok: REST costs for project default returned items"

# e. The page route answers 200. The console is a single-page app: any path answers 200, so this
# only proves the console is up. The route exists because the bundle names it.
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$CONSOLE/cost-insights")
[ "$code" = "200" ] || { echo "FAIL: $CONSOLE/cost-insights answered HTTP $code"; exit 1; }
bundle=$(curl -s --max-time 20 "$CONSOLE/" | grep -o '/static/main\.[0-9a-f]*\.js' | head -1)
curl -s --max-time 30 "$CONSOLE$bundle" | grep -q 'path:"/cost-insights"' \
  || { echo "FAIL: console bundle has no /cost-insights route"; exit 1; }
echo "ok: $CONSOLE/cost-insights answers 200 and the bundle defines the route"
