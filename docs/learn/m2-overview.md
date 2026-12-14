# M2 overview

Every M2 capability is proven by exactly one acceptance test. The whole
suite (`make check && make acceptance`, 26 tests) ran green on 2026-12-12
against the warm k3d `openchoreo` cluster; the timed run below took ~300 s
total. Durations are from that run (`date +%s` around each test); on a cold
cluster the full suite measured 370 s (measured on the first full run).

| Area | What a developer gets (self-service) | Manifest(s) | Test | Measured |
|---|---|---|---|---|
| cells | A second project (`other`) whose workloads are isolated from the first; ingress blocked in both directions | `platform/projects/other.yaml`, `platform/samples/cells/other-svc.yaml` | 13-cell-isolation | 29 s |
| golden http-service | One `ComponentType` render: HTTP service with our limits, readiness, external route | `platform/golden-paths/`, `platform/samples/golden-http/app.yaml` | 14-golden-http-service | 26 s |
| golden worker + cronjob | Background worker and scheduled job from the same golden path | `platform/golden-paths/`, `platform/samples/golden-worker/app.yaml`, `platform/samples/golden-cronjob/app.yaml` | 15-golden-worker-cronjob | 28 s |
| golden web-frontend | Frontend golden path: readiness only, no HPA, external route | `platform/golden-paths/`, `platform/samples/golden-web/app.yaml` | 16-golden-web-frontend | 15 s |
| golden allowlists | Golden paths refuse unlisted workflows/traits with a clear message (`WorkflowNotAllowed`, `InvalidConfiguration`) | `platform/golden-paths/` | 17-golden-allowlists | 2 s |
| endpoint visibility | Endpoints marked external / project / namespace, enforced by the gateway | `platform/samples/visibility/vis-project.yaml`, `vis-namespace.yaml` | 18-endpoint-visibility | 28 s |
| endpoint dependencies | A worker declares `dependencies.endpoints` and gets `HELLO_URL` injected | `platform/samples/dependency/caller.yaml` | 19-endpoint-dependency | 23 s |
| Postgres | Managed Postgres Resource bound to a Component via `envBindings`; `SELECT 1` from the consumer pod | `platform/samples/postgres/resource.yaml`, `dbdemo.yaml` | 20-postgres | 2 s |
| Postgres environments | Same Postgres bound in development, staging, production; production keeps data (Retain) | `platform/samples/postgres/*.yaml.tmpl` | 21-postgres-environments | 12 s |
| secrets | A secret value stored in OpenBao reaches a pod env via `SecretReference` | `platform/samples/secrets/secretdemo.yaml`, `secretreference.yaml` | 22-secrets | 40 s |
| agent MCP | An agent lists components over MCP (`list_components`) with a `service_mcp_client` token | cluster MCP endpoint (`http://api.openchoreo.localhost:8080/mcp`), no new manifest | 23-mcp-read | 1 s |
| agent read-only | The agent identity is refused on write, and the refusal is audited | `platform/base/agent-authz.yaml` | 24-agent-readonly | 2 s |
| multi-cluster | Production runs on a second cluster's data plane `prod` | `platform/multicluster/`, `scripts/install/prod-dataplane.sh`, `scripts/move-production-env.sh` | 25, 26 | done in M3 after Colima went to 10 GiB (docs/learn/multi-cluster.md) |

Tests 25 and 26 need a Colima VM of 10 GiB (see docs/learn/multi-cluster.md).


Learn notes per capability: docs/learn/cells.md, golden-paths.md,
endpoints.md, endpoint-dependencies.md, postgres.md, secrets.md,
agent-mcp.md, agent-authz.md, multi-cluster.md.