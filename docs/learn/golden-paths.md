# Golden paths

A golden path is a namespaced `ComponentType` the platform team owns: a
Component that picks it gets the team's defaults without writing them.
Manifests live in `platform/golden-paths/`, samples in `platform/samples/`.

## http-service

`platform/golden-paths/http-service.yaml` is the installed ClusterComponentType
`service` (`kubectl get clustercomponenttype service -o yaml`) copied into the
`default` namespace as `ComponentType/http-service` (workloadType `deployment`).
A Component selects it with
`componentType: {kind: ComponentType, name: deployment/http-service}`; `kind`
defaults to `ComponentType`, but always write it, because the `kind` defaults
differ per field (`traits[].kind` defaults to `Trait`, workflows to
`ClusterWorkflow`).

### Copied unchanged

The `resources:` block (deployment, service, external and internal HTTPRoute,
env/file ConfigMaps, ExternalSecrets) and the `validations:` block (at least
one endpoint, gateway checks) are the `service` type verbatim.

### Changed

- Resource defaults (environmentConfigs, per environment): requests
  100m/128Mi and limits 500m/512Mi. `service` uses 100m/256Mi for both.
- Parameters `health.path` (default `/healthz`) and `health.port` (default 8080).
- Two embedded traits, `probes` (ClusterTrait `health-probes`) and `autoscaler`
  (ClusterTrait `horizontal-pod-autoscaler`).
- No `allowedTraits` and no `allowedWorkflows` yet (added later in this file), so no
  workflow can build for this type. The sample uses a prebuilt image.

Test 14 deploys `platform/samples/golden-http/app.yaml` (the greeter image with
`health: {path: /greeter/greet, port: 9090}`) and asserts on the rendered
objects: Deployment limits and requests, readiness and liveness probes on
`/greeter/greet` port 9090, and one HPA with min 1, max 3, CPU target 75.

### Three ways to bind an embedded trait

An embedded trait entry is `{kind, name, instanceName, parameters,
environmentConfigs}`. Each value is either concrete or a whole-string CEL
expression such as `${parameters.health.path}`, evaluated against the
ComponentType context. A whole-string `${...}` keeps the type of the value, so
the integer port stays an integer (test 14 checks `port == 9090`).

1. Locked: a literal. The HPA `replicas.min/max` (1 and 3) and
   `targetUtilization.cpu` (75) cannot be changed by a Component.
2. Wired to a parameter: `httpGet.path: ${parameters.health.path}`. The
   developer sets `health.path` on the Component; the trait stays hidden.
3. Per environment: the trait's `environmentConfigs` (here `enabled: true`)
   are bound separately from `parameters`, because the ComponentType's own
   `environmentConfigs` (replicas, resources) are the per-environment surface.
   This path is not exercised by test 14: it is `true` in every environment.
   Wiring it to a ComponentType environmentConfig is untested.

The probe and startup blocks are set explicitly (`startup.enabled: false`,
`environmentConfigs.enabled: true`) so the render does not rely on defaults
being filled in for omitted binding keys.

### Admission versus render time

`kubectl apply --dry-run=server` (used by `make check`) runs the ComponentType
webhook. It validates the parameters and environmentConfigs schemas, the CEL in
`resources`, that a resource id equals the workloadType, trait names and
instanceNames, and that `allowedTraits` does not overlap the embedded traits.
It does not check the embedded trait `parameters` or `environmentConfigs`
bindings against the trait's own schema. A wrong binding passes `make check`
and only shows when the ReleaseBinding is rendered: the Component or
ReleaseBinding never gets Ready, and the status condition names the binding
(`kubectl get component gp-http -n default -o yaml`). That is why test 14
deploys a real Component instead of only dry-running the type. (Webhook checks
per upstream `internal/webhook/componenttype/webhook.go`, read, not run.)

## worker and cronjob

`platform/golden-paths/worker.yaml` (`deployment/worker`) and
`platform/golden-paths/cronjob.yaml` (`cronjob/cronjob`) are copies of the
installed `worker` and `scheduled-task` types. Test 15 deploys one Component of
each (`platform/samples/golden-worker`, `platform/samples/golden-cronjob`) and
asserts the rendered objects.

### worker

- Same `resources:` and `validations:` as the installed `worker`: Deployment,
  env/file config and ExternalSecrets, no Service, no HTTPRoute, and a
  validation that rejects endpoints.
- Only the defaults change: requests 50m/64Mi, limits 250m/256Mi, replicas 1.
- No probes and no embedded traits. A worker has no endpoint to probe, and the
  `health-probes` and HPA traits only patch or create Deployment objects
  (observed manually 2026-12-11 on the installed traits: their patches target
  `apps/v1 Deployment` only, and `health-probes` needs a handler per probe).
- The sample reuses the greeter image without declaring an endpoint. Test 15
  asserts the Deployment (replicas and resources), after the ReleaseBinding is Ready.

### cronjob

- workloadType `cronjob`; the main resource id is `cronjob` (a `batch/v1
  CronJob`), the resource id must equal the workloadType.
- Where a value lives decides who can change it:
  - `environmentConfigs` (per environment, set on the ReleaseBinding):
    `schedule` (default `0 3 * * *`), `imagePullPolicy` and `resources`
    (requests 50m/64Mi, limits 250m/256Mi). A schedule is an environment
    decision, so production can run at a different time than development.
  - `parameters` (per Component): `backoffLimit` 2, `activeDeadlineSeconds`
    600, `concurrencyPolicy` Forbid, history limits 3/1, `restartPolicy`
    OnFailure, optional `timeZone`.
- No endpoints, no embedded traits, no `validations` (the installed
  `scheduled-task` has none either).
- The sample is a busybox image that echoes. The CronJob fires at 03:00, so
  the test never starts a pod; it asserts the CronJob object, not a run.
  The test polls for the CronJob object (up to 120 s) and does not depend on
  the ReleaseBinding status.
- Do not copy upstream's cronjob sample for resources: it puts `resources`
  under Component `parameters`, but in the installed type they are
  environmentConfigs.

## web-frontend

`platform/golden-paths/web-frontend.yaml` (`deployment/web-frontend`) is the
installed `web-application` type with our defaults; its `resources:` are the
same as `service`. Test 16 deploys `platform/samples/golden-web/app.yaml`, the
greeter image standing in for a frontend (probe overridden to
`/greeter/greet`, port 9090).

### What differs from web-application

- Defaults: requests 50m/64Mi, limits 200m/256Mi, replicas 1.
- Parameters `health.path` (default `/`) and `health.port` (default 8080),
  wired into an embedded `health-probes` trait.
- Readiness probe only. The trait binds `liveness` and `startup` with
  `enabled: false`, so the Deployment has no `livenessProbe`. Our choice, not an
  upstream rule: a static frontend that is slow to start would be restarted by a
  liveness probe, while readiness only takes it out of the Service. Test 16
  asserts `livenessProbe == null`.
- No HPA trait. Test 16 asserts zero HorizontalPodAutoscalers for the component.
- The validation requires at least one HTTP endpoint that is also `external`:
  `${workload.endpoints.exists(name, ep, ep.type == 'HTTP' && "external" in ep.visibility)}`.
  It combines the `web-application` rule (HTTP) with the `external` check
  from `service`, and was admitted by the cluster (`make check`). The test deploys
  an external endpoint only and asserts the external HTTPRoute exists
  (label `openchoreo.dev/endpoint-visibility=external`); it does not exercise
  the rejecting side of the rule.
- Still no `allowedTraits` or `allowedWorkflows`.

## allowlists

Each golden-path type now lists what a Component may attach, in `spec`:

| Type | allowedWorkflows | allowedTraits |
|---|---|---|
| http-service | ClusterWorkflow dockerfile-builder | ClusterTrait observability-alert-rule |
| web-frontend | ClusterWorkflow dockerfile-builder | ClusterTrait observability-alert-rule |
| worker | ClusterWorkflow dockerfile-builder | health-probes, horizontal-pod-autoscaler, observability-alert-rule |
| cronjob | ClusterWorkflow dockerfile-builder | none (omitted) |

Every entry has an explicit `kind`: `allowedTraits[].kind` defaults to `Trait`
and `allowedWorkflows[].kind` to `ClusterWorkflow`. Omitted means none allowed.
Traits that a type embeds (`probes`, `autoscaler` in http-service,
`probes` in web-frontend) must not appear in its `allowedTraits`; the
ComponentType webhook rejects the overlap (upstream
`internal/webhook/componenttype/webhook.go`, read, not run). Embedded traits
are not affected by `allowedTraits`.

### Where it is enforced

Not at admission. The Component webhook only checks trait instanceNames. The
Component controller checks, in order, and the first failure sets
`Ready=False` and stops: the ComponentType exists, the workflow is allowed
(only when `spec.workflow` is set), the Workload exists, the traits are allowed,
the traits exist. So a bad Component is accepted by `kubectl apply` and shows up
in its status; `make check` cannot catch it. Test 17 (all with
`autoDeploy: false`, so nothing builds or runs) asserts it:

- paketo workflow on `http-service`: `WorkflowNotAllowed` (no Workload needed,
  the workflow check runs first)
- dockerfile-builder: passes the workflow check and stops at `WorkloadNotFound`
- trait `persistent-volume-claim` with a Workload: `InvalidConfiguration`,
  message containing `not in the allowed list`
- trait `observability-alert-rule` with a Workload: `Ready=True`, `Reconciled`
- all four types have `allowedWorkflows == [dockerfile-builder]`

### Why only dockerfile-builder

The installed types allow paketo, gcp and ballerina builders as well. Our types
intentionally allow fewer: the paketo builder fails on arm64
(see [workflow-runs.md](workflow-runs.md) and the header of
`platform/samples/built/component.yaml`). Only dockerfile-builder was tested on both architectures.
The installed ClusterComponentTypes are unchanged, so `deployment/service`,
used by the `built` sample, keeps all four workflows.
