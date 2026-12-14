# Agent authz: a read-only identity

An AI agent gets its own identity and a role that can only view. Through the MCP
server a read works, a write is refused, and the refusal is in the audit log.
Proven by `tests/acceptance/24-agent-readonly.sh`. Builds on `docs/learn/agent-mcp.md`
(endpoint, SSE parsing, token request).
Agents write through the API or a reviewed change, never directly.

## The identity

Thunder application `mcp-e2e-subject-client` (secret `mcp-e2e-subject-secret`,
`client_credentials`, `client_secret_post`). It is an upstream test client that
ships with no permissions at all, repurposed here as "the agent". The role
binding matches on the token claim `client_id`.

```bash
curl -s -X POST http://thunder.openchoreo.localhost:8080/oauth2/token \
  -d grant_type=client_credentials -d client_id=mcp-e2e-subject-client \
  -d client_secret=mcp-e2e-subject-secret \
  --data-urlencode resource=http://api.openchoreo.localhost:8080/mcp | jq -r .access_token
```

Follow-up, not done: a dedicated Thunder application per agent (created through
the ThunderID management API) instead of reusing this test client.

## The role

`platform/base/agent-authz.yaml` holds an `AuthzRole` `agent-reader` and an
`AuthzRoleBinding` `agent-reader-binding`, both namespaced in `default`. Actions:
`namespace:view`, `project:view`, `component:view`, `workload:view`,
`environment:view`, `deploymentpipeline:view`, `componentrelease:view`,
`releasebinding:view`. Nothing that creates, updates or deletes.

Kind that worked: the namespaced pair (`AuthzRole` + `AuthzRoleBinding`) is
honoured by the MCP tool filter; no cluster-scoped fallback was needed.
The binding takes effect at once (measured: 17 tools right after apply, 0 right
after delete), despite the 10-minute `resync_interval`. The file is under
`platform/base/`, so `make platform` applies it and the drift test (`10-drift.sh`)
covers it.

## What the agent can and cannot do

- `tools/list` shows only the tools it may call: 17 read tools (`list_components`,
  `get_component`, `list_projects`, `list_environments`, `get_workload`,
  `list_release_bindings`, ...). `create_component` is not listed.
- `list_components` for default/default returns `hello`.
- `tools/call create_component` returns a JSON-RPC error:

  ```
  not authorized to call tool "create_component": missing permission "component:create": missing required permission
  ```

  and nothing is created on the cluster.
- Never use `?filterByAuthz=false` on the MCP URL; it turns the filter off.

## Reading the audit line

The refusal is one JSON line from the `openchoreo-api` pod:

```bash
kubectl logs -n openchoreo-control-plane deploy/openchoreo-api --since=10m | grep AUDIT-LOG \
  | jq -c 'select(.surface=="mcp" and .result=="denied")'
```

Fields that matter: `surface` `mcp`, `action` `create_component`, `result`
`denied` (an authenticated subject refused; no subject or a policy-engine
outage would be `failure`), `actor.id` and `actor.entitlements.client_id` (the
agent's client id), `resource` (`type`, `namespace`, `project`, `name` taken
from the call arguments, here `agent-denied-probe`), `operation_id`
`CreateComponent`.

## Reads are not audited

`list_components` and the other reads leave no `AUDIT-LOG` line, allowed or not;
only the API `ACCESS-LOG` shows `POST /mcp`, with no tool name and no actor.
`tools/list` is never audited either. Measured: only the `denied` write events
appeared for `"surface":"mcp"`. So the read is proven by the MCP response and the
write by the error plus the audit event. If you need an audit trail of agent
reads, this install does not give you one.
