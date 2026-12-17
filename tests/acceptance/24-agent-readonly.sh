#!/bin/bash
# A read-only agent identity: through the MCP server it can list and read, a
# write is refused, nothing is created, and the refusal is in the audit log.
# See docs/learn/agent-authz.md.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/env.sh"
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="agent identity is read-only (create refused, audited)"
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

THUNDER=$THUNDER_URL
MCP=$API_URL/mcp
# Upstream permission-less test client, used here as "the agent".
CLIENT_ID=mcp-e2e-subject-client
CLIENT_SECRET=mcp-e2e-subject-secret

for c in kubectl curl jq; do command -v "$c" >/dev/null || { echo "FAIL: $c required"; exit 1; }; done

# a. Role + binding (same flags as `make platform`) and the hello sample.
kubectl apply --server-side --force-conflicts --field-manager=starter-kit -f platform/base/agent-authz.yaml >/dev/null
kubectl apply -f platform/samples/hello/component.yaml -f platform/samples/hello/workload.yaml >/dev/null

# b. Token for the agent (never written to disk).
tok=$(curl -s --max-time 10 -X POST "$THUNDER/oauth2/token" \
  -d grant_type=client_credentials -d "client_id=$CLIENT_ID" -d "client_secret=$CLIENT_SECRET" \
  --data-urlencode "resource=$MCP" | jq -r '.access_token // empty')
[ -n "$tok" ] || { echo "FAIL: no access_token for $CLIENT_ID"; exit 1; }
echo "ok: agent token obtained (${#tok} chars)"

mcp() { # json-rpc body -> JSON-RPC response (SSE data line)
  curl -s --max-time 20 -X POST "$MCP" -H "Authorization: Bearer $tok" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d "$1" | sed -n 's/^data: //p' | head -1
}

# c. The binding takes effect: list_components appears, create_component never does.
tools=""
deadline=$((SECONDS + 120))
while [ "$SECONDS" -lt "$deadline" ]; do
  tools=$(mcp '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')
  printf '%s' "$tools" | jq -e '[.result.tools[]?.name] | index("list_components")' >/dev/null 2>&1 && break
  sleep 5
done
printf '%s' "$tools" | jq -e '[.result.tools[]?.name] | index("list_components")' >/dev/null 2>&1 \
  || { echo "FAIL: tools/list never listed list_components within 120s (binding not honoured?): $(printf '%s' "$tools" | head -c 300)"; exit 1; }
if printf '%s' "$tools" | jq -e '[.result.tools[].name] | index("create_component")' >/dev/null; then
  echo "FAIL: agent sees create_component in tools/list"; exit 1
fi
echo "ok: tools/list has list_components, not create_component ($(printf '%s' "$tools" | jq '.result.tools|length') tools)"

# d. Read works.
res=$(mcp '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_components","arguments":{"namespace_name":"default","project_name":"default"}}}')
printf '%s' "$res" | jq -e '[.result.structuredContent.components[]?.name] | index("hello")' >/dev/null \
  || { echo "FAIL: list_components did not list hello: $(printf '%s' "$res" | head -c 300)"; exit 1; }
echo "ok: list_components lists hello"

# Denied create_component events for the probe so far (a re-run must see a new one).
denied() {
  kubectl logs -n openchoreo-control-plane deploy/openchoreo-api --since=1h 2>/dev/null | grep AUDIT-LOG \
    | jq -c --arg id "$CLIENT_ID" 'select(.surface=="mcp" and .action=="create_component" and .result=="denied")
        | select(any(.actor.entitlements.client_id[]?; .==$id)) | select(.resource.name=="agent-denied-probe")' 2>/dev/null || true
}
before=$(denied | wc -l)

# e. Write is refused.
res=$(mcp '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_component","arguments":{"namespace_name":"default","project_name":"default","name":"agent-denied-probe","component_type":"deployment/service"}}}')
msg=$(printf '%s' "$res" | jq -r '.error.message // empty')
case "$msg" in
  *"not authorized"*component:create*) echo "ok: create_component refused: $msg" ;;
  *) echo "FAIL: create_component was not refused as expected: $(printf '%s' "$res" | head -c 300)"; exit 1 ;;
esac

# f. Nothing was created.
if kubectl get component agent-denied-probe -n default >/dev/null 2>&1; then
  echo "FAIL: component agent-denied-probe exists"; exit 1
fi
echo "ok: agent-denied-probe was not created"

# g. The refusal is in the audit log (reads are not audited). The audit log is enabled
# together with the observability plane; a live cluster without that add-on has none.
if [ "$STARTER_KIT_MODE" = cluster ] && [ "${WITH_OBSERVABILITY:-false}" != true ]; then
  echo "skip: audit log check (needs the observability add-on)"
  WHAT="agent identity is read-only (create refused; audit not checked)"
  exit 0
fi
hit=""
deadline=$((SECONDS + 60))
while [ "$SECONDS" -lt "$deadline" ]; do
  [ "$(denied | wc -l)" -gt "$before" ] && { hit=$(denied | tail -1); break; }
  sleep 5
done
if [ -z "$hit" ]; then
  # Flaked once under load (2026-12-12, cause unknown): show what the log held.
  echo "FAIL: no denied create_component audit event for $CLIENT_ID within 60s (before=$before)"
  kubectl logs -n openchoreo-control-plane deploy/openchoreo-api --since=10m 2>/dev/null | grep AUDIT-LOG \
    | jq -c 'select(.surface=="mcp") | {action, result, resource: .resource.name, ts: .timestamp}' 2>&1 | tail -5
  exit 1
fi
echo "ok: audit log has the denial: $(printf '%s' "$hit" | jq -c '{surface,action,result,actor:.actor.id,resource:.resource.name}')"
