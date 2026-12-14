# Observability alerts: one rule that fires

Alert rules are **not written by hand**. Attach the `observability-alert-rule`
ClusterTrait to a Component and the controller renders an
`ObservabilityAlertRule` (group `openchoreo.dev`) in the observability
data-plane namespace, named `<releasebinding>-<releaseHash>-<instanceName>`
(ours: `built-development-cd372079-built-greeted-log-alert` in
`dp-default-default-development-<hash>`), then registers it in the observer
backend (`.status.backendMonitorId`, `.status.phase: Ready`).

## Trait parameters (`kubectl explain trait.spec` / ClusterTrait)

- Required: `description`, `source`, `condition`.
- `source.type`: `log` | `metric` | `budget`; `source.query` is the log
  search term (or metric name).
- `condition`: `window` (default `5m`), `interval` (default `1m`),
  `operator` (`gt|lt|gte|lte|eq`, default `gt`), `threshold` (integer,
  default 10). The backend **rejects threshold 0**: rule phase went
  `Error` with `condition.threshold must be greater than zero`. So a
  "fires on any occurrence" log alert is `operator: gte, threshold: 1`.
- `severity`: `info|warning|critical` (default `warning`).
- Per-environment toggles (`enabled`, `actions`) live in the
  ReleaseBinding's `traitEnvironmentConfigs`, keyed by `instanceName`.
  Defaults (`enabled: true`, no actions) were enough here, so the map was
  not needed.

## A notification channel is mandatory

Without one, the ReleaseBinding condition is `RenderingFailed`:
`A notification channel is mandatory for alert rules (incident-only rules
are not supported)`. Fix: create an
`ObservabilityAlertsNotificationChannel` (kind from
`openchoreo.dev/v1alpha1`) in the component namespace with
`spec.environment`, `spec.type: webhook|email`, `webhookConfig.url`, and
`isEnvDefault: true` so the trait renderer picks it up. The controller
syncs it into the observability plane (ConfigMap + Secret).

Two gotchas measured 2026-12-11:

1. After creating the channel, the controller-manager logged
   `Default notification channel not configured` but did **not** retry the
   ReleaseBinding on its own. Annotating the ReleaseBinding
   (`kubectl annotate releasebinding built-development -n default
   reconcile-probe=1 --overwrite`) forced a reconcile and the rule
   appeared.
2. `platform/samples/built/component.yaml` and the trait variant
   (`platform/observability-alert-rule.yaml`) are both the Component
   `built`; plain `kubectl apply` replaces the spec, so tests must apply
   the plain file first and the trait file after (test 12 does).

## Choosing a triggerable condition

`built` logs one `{"msg":"greeted"}` line per request through the gateway;
`hello` only logs a startup line, so a log alert on `greeted` with
`gte 1 / 1m / 5m` fires from a single request. Generate traffic via the
ReleaseBinding's `status.endpoints[].externalURLs.http` host/port/path +
`/greeter/greet`.

## Querying fired alerts

`POST http://observer.openchoreo.localhost:11080/api/v1alpha1/alerts/query`
(same Bearer token as the log/metric APIs) with
`{"startTime","endTime","limit","searchScope":{"namespace","project",
"component","environment"}}`. **There is no status field**: an alert is
fired iff an entry appears in `.alerts`, each with `alertId`,
`alertValue`, `metadata.alertRule.{name,severity,description,source,
condition}`, `notificationChannels`, `timestamp`. With `interval: 1m`,
poll for a few minutes after the traffic. The entry shows up roughly one
evaluation interval after the matching log line lands.

## The rule evaluates immediately on registration

Measured 2026-12-11: the alert fired ~seconds after the rule hit
`phase: Ready`. The first evaluation runs against the trailing `window`
(5m) of already-ingested logs, so recent `greeted` lines (e.g. from the
deploy test's own curl) can fire it before the test sends any traffic.
Consequence for tests: start the query window **before** attaching the
trait, not after the rule is Ready, or the fired alert timestamps earlier
than the window and the query returns `total: 0`.

## Notification delivery is best-effort

The webhook delivery failed with `notification destination is not
allowed: 127.0.0.1 is a loopback, link-local or other special-purpose
address` (SSRF protection in the alert-service), yet the alert still
fired and was recorded with its `alertID`. Delivery failures do not
affect the fired-alert query.

## Duplicate alerts are suppressed for an hour and not recorded

Measured 2026-12-11: a second run of the acceptance suite matched the
condition again (observer logged `Alert suppressed (duplicate within
suppression window)`) but recorded nothing, so `alerts/query` kept
returning `total: 0` even though the rule was firing. The observer
dedupes per (rule, namespace, component-UID) within
`ALERT_SUPPRESSION_WINDOW` (`1h` by default, set in the Helm-managed
`observer-config` ConfigMap of the observability plane), and a
suppressed match is **not stored at all**. Alert entries live in a
SQLite store on the `observer-alerts-data` PVC, so they outlive
observer restarts (the observer image is distroless: no shell to clean
up with). `ALERT_SUPPRESSION_WINDOW=0` disables the check
(`AlertSuppressionWindow <= 0` skips it); test 12 patches the
ConfigMap and restarts the observer before registering the rule so
every run sees a fresh fired alert. A plain `helm upgrade` of the
observability plane would restore `1h`, so the test re-patches on each
run.

## A concurrent plain apply of the Component deletes the rule

Measured 2026-12-11: the trait apply reported
`component.openchoreo.dev/built configured` and the controller logged the
ReleaseBinding reconciling with `observabilityReleaseOp: created,
observabilityResourceCount: 1`, so the rule was rendered. **Seven seconds
later** another `kubectl apply` of the plain `component.yaml` (from a
concurrent session on the same cluster) replaced the spec, the component
controller recomputed the hash back to the plain release, and the
releasebinding controller logged `Deleted stale observability Release ...
reason: "no observability resources to deploy"`, finalizing the
observability release and deleting the rendered rule (and its alert
entries, which the observer removes when the rule is deregistered). The
acceptance test then waited 300s for a rule that could never appear.

Two lessons:

1. **`configured` is not `Ready`.** The apply succeeding only means the
   API accepted the spec; the rule appears (or doesn't) a few seconds
   later via the controllers. A test that treats the apply line as proof
   will miss exactly this failure.
2. **The cluster is shared.** Any session (or CI job) applying the plain
   sample Component wipes the trait. Test 12 is self-healing: while
   waiting for the rule and while polling for the fired alert, it
   re-applies the trait file (up to 3 times) if the rule goes missing,
   and re-sends the greet traffic on a mid-poll re-apply so the trailing
   5m log window stays warm for the immediate evaluation on
   re-registration.