# Acceptance suite: what each test proves

Which capabilities have acceptance coverage, and which do not. Every capability is covered; only teardown has no test.

## Conventions

- `make acceptance` runs `tests/acceptance/*.sh` in name order under the
  cluster lock (`scripts/with-cluster-lock.sh`), stopping at the first failure.
- Each test prints exactly one final line: `[PASS] <what>` or `[FAIL] <what>`.
  A uniform block right after the preamble implements it:

  ```bash
  WHAT="<what>"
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
  ```

  - The EXIT trap is installed immediately, so even an early `command -v`
    guard failure prints `[FAIL]`.
  - The trap captures `rc=$?` before running `cleanup()`, so a cleanup's own
    status can never mask the test's; `|| true` tolerates tests with no
    `cleanup()`.
- Tests that invoke another test run the child with `ACC_CHILD=1`: the child
  stays silent on success (the caller prints its own single line) and always
  prints `[FAIL]` on failure. Test dependencies: 11->08->07, 12->08, 21->20. A green run
  prints exactly 24 `[PASS]` lines (tests 00-24, no 17).
- Every test is self-contained and order-independent: it applies its own
  prerequisites with `kubectl apply` and never calls `make up`.
- Destructive steps stay out of the suite: `make down` / `check-down.sh` would
  tear down the very cluster the suite runs on. That is why teardown
  is the only capability without a test, by design.

## The M1 map

| Test | Proves |
| --- | --- |
| 03-sample-component.sh | sample Component `hello` becomes Ready - component-workload.md |
| 04-sample-reachable.sh | `hello` reachable through the data-plane gateway, HTTP 200 - gateway.md |
| 05-promote-staging.sh | `hello` promoted to staging (Ready, route, HTTP 200) - promote-to-staging.md |
| 06-promote-production.sh | `hello` promoted to production (same release, Ready) - promotion.md |
| 07-build-buildpacks.sh | container image built via WorkflowRun - workflow-runs.md |
| 08-deploy-built-image.sh | built image deployed and reachable, HTTP 200 - deploy-built-image.md |
| 09-platform-manifests.sh | platform manifests apply idempotently - platform-manifests.md |
| 10-drift.sh | no drift between cluster and `platform/base` - kubectl-diff.md |
| 11-logs-metrics.sh | logs and metrics ingested into the ObservabilityPlane - observability-plane.md |
| 12-alert-fires.sh | alert rule fires after matching traffic - observability-alerts.md |
| (the suite itself) | a green `make acceptance` is the proof; no separate test file |

Each runtime capability has exactly one test (03-12). The suite as a whole is proven by being green.

## Reference: tests outside M1

Before M1 (bootstrap):

| Test | Proves |
| --- | --- |
| 00-planes-healthy.sh | suite guard: all pods Running or Completed before anything else |
| 01-up-idempotent.sh | `make up` is idempotent (two runs, both exit 0) - install.md |
| 02-smoke.sh | console, API and admin login work - auth.md |

(Teardown: no test, by design - see above.)

Post-M1:

| Test | Proves |
| --- | --- |
| 13-cell-isolation.sh | cells isolate ingress in both directions - cells.md |
| 14-golden-http-service.sh | golden path http-service renders our defaults - golden-paths.md |
| 15-golden-worker-cronjob.sh | golden paths worker and cronjob render our defaults |
| 16-golden-web-frontend.sh | golden path web-frontend renders our defaults |
| 17-golden-allowlists.sh | golden path allowlists enforce workflows and traits - golden-paths.md |
| 18-endpoint-visibility.sh | endpoint visibility matrix holds - endpoints.md |
| 19-endpoint-dependency.sh | workload dependencies inject HELLO_URL - endpoint-dependencies.md |
| 20-postgres.sh | managed Postgres answers SELECT 1 - postgres.md |
| 21-postgres-environments.sh | Postgres bound in development, staging and production |
| 22-secrets.sh | SecretReference syncs a secret into the pod env - secrets.md |
| 23-mcp-read.sh | agent reads components over MCP - agent-mcp.md |
| 24-agent-readonly.sh | agent identity is read-only - agent-authz.md |
| 25-second-data-plane.sh | second data plane prod connected, pods healthy, memory ok - multi-cluster.md |
| 26-multi-cluster-promotion.sh | hello production runs on the second data plane - multi-cluster-promotion.md |
| 31-console-http-service.sh | console scaffolder creates ss-http end to end - self-service.md |
| 32-console-golden-paths.sh | console golden paths worker, cronjob, web-frontend - self-service.md |
| 33-console-visibility.sh | console-created external endpoint reachable through the gateway - self-service.md |
| 34-console-secret-env.sh | console-created component gets the OpenBao value - self-service.md |
| 35-console-postgres.sh | console creates a Ready Postgres Resource - self-service.md |
| 36-new-namespace.sh | new-namespace.sh creates and removes a team namespace - namespaces.md |
| 37-migrate-workload.sh | migrate-workload.sh moves a workload between namespaces - migration.md |
| 38-migrate-with-secret.sh | migration carries the secret, refuses to strand a dependant - migration.md |
| 39-golden-security.sh | golden paths render the security baseline - security-baseline.md |
| 40-pod-security.sh | app namespaces enforce Pod Security baseline - security-baseline.md |
| 41-install-profile.sh | install options come from the profile - install.md |
| 43-argo-workflows-image.sh | workflow plane images and `--executor-image` are Argo Workflows v4.0.15 or newer - workflow-runs.md |
