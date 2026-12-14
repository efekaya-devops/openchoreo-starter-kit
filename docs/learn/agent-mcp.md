# Agent MCP: connect with a token and list components

How an agent reaches the OpenChoreo control-plane MCP server and reads.
Proven by `tests/acceptance/23-mcp-read.sh` (read tools only).

## Endpoint and transport

- URL: `http://api.openchoreo.localhost:8080/mcp` (HTTPRoute `openchoreo-api`
  to the API service; the same listener as the REST API).
- Transport: MCP streamable HTTP, stateless. POST a JSON-RPC body; no
  `initialize` and no session id are needed before `tools/list` or `tools/call`.
- Send `Content-Type: application/json` and `Accept: application/json, text/event-stream`.
  Measured by test 23 (step f): the call also works without the `Accept` header (curl default).
- The answer is Server-Sent Events, one event per answer:

  ```
  event: message
  data: {"jsonrpc":"2.0","id":1,"result":{...}}
  ```

  Extract the JSON with `sed -n 's/^data: //p'`.
- Toolsets enabled here: namespace, project, component, deployment, build, pe,
  resource (130 tools for an admin). `?toolsets=component,namespace` narrows
  `tools/list`. Never use `?filterByAuthz=false`: it turns off the permission
  filter on the MCP layer.

## Token

Client-credentials grant against Thunder, using the upstream dev client
`service_mcp_client` / `service_mcp_client_secret` (token valid 86400 s):

```bash
curl -s -X POST http://thunder.openchoreo.localhost:8080/oauth2/token \
  -u service_mcp_client:service_mcp_client_secret \
  -d grant_type=client_credentials \
  --data-urlencode resource=http://api.openchoreo.localhost:8080/mcp | jq -r .access_token
```

Measured by test 23 (step f): a token requested without `resource` is also accepted by `/mcp`
(HTTP 200); the test keeps it as the documented form. This client is bound to
the `admin` ClusterAuthzRole (`mcp-tryout-client-binding`), so its token can also
write. Use it for reads only; `docs/learn/agent-authz.md` gives an agent a
read-only identity. Do not store a token in a file.

Without a token: HTTP 401, `www-authenticate: Bearer resource_metadata="http://api.openchoreo.localhost:8080/.well-known/oauth-protected-resource"`,
body `{"error":"MISSING_TOKEN",...}`.

## Requests

```bash
M=http://api.openchoreo.localhost:8080/mcp
H=(-H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')
curl -s -X POST $M "${H[@]}" -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
curl -s -X POST $M "${H[@]}" -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_components","arguments":{"namespace_name":"default","project_name":"default"}}}'
```

- `tools/list`: tool names at `.result.tools[].name`.
- `list_components` takes `namespace_name` and `project_name` (both required),
  optional `limit` and `cursor`. The result is at `.result.structuredContent.components[]`
  with `name`, `namespace`, `projectName`, `componentType`, `status`,
  `latestRelease`, `autoDeploy`, `createdAt`; `.result.content[0].text` holds the
  same JSON as a string.

## Reads are not in the audit log

`list_components` and other reads are exempt from the audit log upstream, and MCP
audit only covers state-changing tools. A read leaves only an `ACCESS-LOG`
line (`"component":"mcp","method":"POST","path":"/mcp","status":200`), with no
tool name and no actor. Measured: after these calls, zero `"surface":"mcp"`
lines appeared. Refused writes are audited: see `docs/learn/agent-authz.md`.
