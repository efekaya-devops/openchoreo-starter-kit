# ObservabilityPlane: querying logs and metrics

The install (`--with-observability`) registers an ObservabilityPlane. Its
query API is served by the observer service:
`http://observer.openchoreo.localhost:11080` (`/health` → 200). Every
`/api/v1/*` call needs `Authorization: Bearer <token>`; the token comes
from the same Thunder OAuth flow as `tests/acceptance/02-smoke.sh`
(authorize → executionId → /flow/execute → callback → code → token).

## Query endpoints

- **Logs**: `POST /api/v1/logs/query` with
  `{"startTime","endTime" (RFC3339 UTC),"limit",
  "searchScope":{"namespace","project","component","environment"}}`.
  Response: `{"logs":[{"timestamp","log","level","metadata"}], "total",
  "tookMs"}`.
- **Metrics**: `POST /api/v1/metrics/query` with the same `searchScope`
  plus `"metric"`. `"resource"` returns arrays `cpuUsage`, `memoryUsage`,
  `cpuRequests`, `cpuLimits`, `memoryRequests`, `memoryLimits`.
  `"metric":"http"` returned `{}` for the greeter (no HTTP metrics), so
  tests assert on `resource`.
- `searchScope.project` is **required** whenever `component` is set.
  Without it the API answers 400 `searchScope.project is required when
  searchScope.component is provided`.

## Windows are respected, points align to the window

Probed 2026-12-11 with `built`:

- A future window (start +1 h) returns `{}` for metrics and `total: 0`
  for logs, so the API does filter by `startTime`/`endTime`.
- Resource metric points align to the query window: a 90 s window
  returned 1 point exactly at `startTime`; a 10 min window returned 3
  points from `startTime` to `endTime` (~5 min step). So a window that
  starts at the test's own start time can never match points from
  earlier runs, but the point value reflects usage at that moment, not
  anything the test did afterwards.

## Which component logs requests

Measured 2026-12-11: the `hello` image
(`ghcr.io/openchoreo/samples/greeter-service:latest`) logs only its
startup line (`Starting HTTP Greeter on port 9090`); 3 requests through
the gateway produced **0** new log lines. The `built` component (the deploy-built-image test,
image built from `service-go-greeter`) logs one `"msg":"greeted"` line
per request; 3 requests → 3 lines, queryable within seconds. Test 11
therefore drives `built` (`/built-greeter-api/greeter/greet` through the
gateway) and asserts both a log line and cpu/memory points since its own
start time. No `kubectl rollout restart` trick is needed.