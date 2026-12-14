# Console self-service (the Create button)

The Create page is a Backstage scaffolder flow. The console regenerates its
Template catalog every 5 min (`OPENCHOREO_CATALOG_SYNC_FREQUENCY=300`) from
ComponentTypes, ClusterComponentTypes, ClusterResourceTypes and
ClusterProjectTypes; `GET /api/catalog/entities/by-query?filter=kind=template`
lists them. Running a template POSTs a task to
`/api/scaffolder/v2/tasks`; the action `openchoreo:component:create` (upstream
`openchoreo/backstage-plugins` v1.3.4, `plugins/scaffolder-backend-module-openchoreo/src/actions/component.ts`, read not run)
POSTs a Component to `/api/v1/namespaces/{ns}/components`, then a Workload to
`/api/v1/namespaces/{ns}/workloads` built from `workloadDetails.endpoints`,
`.envVars`, `.fileMounts` and `.traits`. **The action has no input for
workload dependencies**; dependencies are set on the Workload later, outside
the create form.

## What a developer can do in the console (matrix)

Sources: "test N" = console tests 31-35; upstream =
openchoreo/backstage-plugins v1.3.4, read not run, line quoted below;
everything else "not tested". "Platform team only" = yes where the console
has no input for it (upstream source), otherwise not tested. The doc column
points to the manifest route.

| Capability | Console: create | Console: change later | Platform team only | Proven by | Manifest route (doc) |
|---|---|---|---|---|---|
| Component from an image | yes | not tested | no | test 31 | docs/learn/component-workload.md |
| Golden paths | yes | not tested | no | tests 31, 32 | docs/learn/golden-paths.md |
| Build from source | not tested | build button: upstream [1] | not tested | not tested | docs/learn/workflow-runs.md |
| Promote to staging / production | not tested | promote action: upstream [2] | not tested | not tested | docs/learn/promotion.md |
| Endpoint visibility | yes | not tested | no | test 33 | docs/learn/endpoints.md |
| Endpoint dependency | no: upstream [3] | Dependencies tab: upstream [4] | at create: yes, upstream [3]; later: not tested | not tested | docs/learn/endpoint-dependencies.md |
| Postgres | Resource yes, with the console's binding call | wiring: Dependencies tab, upstream [4] | wiring at create: yes, upstream [3] | test 35 (Resource only) | docs/learn/postgres.md |
| Secret as env var | yes, given a SecretReference | not tested | the SecretReference: not tested | test 34 | docs/learn/secrets.md |
| Logs and metrics | not tested | not tested | not tested | not tested | docs/learn/observability-plane.md |
| Alerts | not tested | not tested | not tested | not tested | docs/learn/observability-alerts.md |
| Projects (cells) | not tested | not tested | not tested | not tested | docs/learn/cells.md |
| Agent access (MCP) | not tested | not tested | not tested | not tested | docs/learn/agent-mcp.md |

Each of tests 31-35 prints exactly one `[PASS]`/`[FAIL]` line (measured
2026-12-12: `bash tests/acceptance/NN-*.sh | grep -cE '^\[(PASS|FAIL)\]'` = 1
for 31, 32, 33, 34, 35).

Upstream lines (paths under `plugins/`, tag v1.3.4, re-checked 2026-12-12):

1. `openchoreo/src/components/Workflows/OverviewCard/useWorkflowsSummary.ts:171` `const triggerBuild = async () => {`
2. `openchoreo/src/components/Environments/hooks/usePromotionAction.ts:61` `onPromote: (targetEnvName: string) => void | Promise<void>;`
3. `scaffolder-backend-module-openchoreo/src/actions/component.ts`: the input schema lists `namespaceName, projectName, componentName, displayName, description, componentType, component_type_kind, deploymentSource, autoDeploy, containerImage, ciPlatform, ciIdentifier, workflow, component_type_workload_type, workloadDetails, repo_url, branch, component_path, gitSecretRef, workflow_parameters, traits, external_ci_info`; no dependencies.
4. `openchoreo/src/components/Environments/Workload/WorkloadEditor/WorkloadEditor.tsx:71` `{ id: 'dependencies', label: 'Dependencies' },`

## Template refs

| Template ref | Source | Proven in this repo |
|---|---|---|
| `template:default/template-http-service` | console-generated golden path | yes, test 31: Component `deployment/http-service`, Workload endpoint `http` port 9090 visibility `project`, ReleaseBinding Ready, endpoint answers `Hello, Stranger!` |
| `template:default/template-worker` | console-generated golden path, title `Golden path: Worker` | yes, test 32: Component `deployment/worker`, no endpoints, ReleaseBinding Ready, pod Running |
| `template:default/template-cronjob` | console-generated golden path, title `Golden path: Cronjob` | yes, test 32: Component `cronjob/cronjob`, no endpoints, ReleaseBinding Ready, CronJob exists |
| `template:default/template-web-frontend` | console-generated golden path, title `Golden path: Web frontend` | yes, test 32: Component `deployment/web-frontend`, external HTTP endpoint 9090, ReleaseBinding Ready, pod Running |
| `template:openchoreo-cluster/template-service`, `-web-application`, `-worker`, `-scheduled-task` | upstream templates | listed by the catalog query only; not run here |
| `template:openchoreo-cluster/template-resource-postgres` | upstream resource template | yes, test 35: Resource `ss-db` type `postgres`, Ready; see "Postgres from the console" below |
| `template:openchoreo-cluster/template-resource-valkey`, `-nats` | upstream resource templates | listed by the catalog query only; not run here |

## Login, in five lines

1. `GET $C/api/auth/openchoreo-auth/start?scope=openid&origin=$C&flow=popup&env=development` redirects to Thunder, the OpenChoreo identity provider, which returns an `executionId`/`authId`.
2. Two `POST $T/flow/execute` calls: first `{"executionId":...}` to see the flow and its `challengeToken`, then the same with `action` + `inputs:{username,password}` to get an `assertion`.
3. `POST $T/oauth2/auth/callback` with `{authId, assertion}` returns a frame URL whose page holds a `decodeURIComponent('...')` payload.
4. Decoding that payload gives `backstageIdentity.token` (Backstage) and `providerInfo.accessToken` (OpenChoreo).
5. Every `/api/*` call without a token returns 401 `Missing credentials`; the Backstage token goes in `Authorization: Bearer`.

## OPENCHOREO_USER_TOKEN

The scaffolder task body carries `secrets:{OPENCHOREO_USER_TOKEN:<openchoreo-access-token>}`; the action uses it to call the OpenChoreo API as the logged-in user. The browser's form decorator adds it automatically. Without it the task fails with `User authentication token not available`.

Task status: poll `GET /api/scaffolder/v2/tasks/<id>` until `.status` is `completed` or `failed`; log messages at `GET .../tasks/<id>/events` (`.[]|select(.type=="log")|.body.message`).

## Endpoint visibility chosen in the form

The Create form's `handleAddEndpoint` (`WorkloadDetailsField.tsx` v1.3.4)
defaults a new endpoint to `{type: 'HTTP', port: 8080, visibility:
['external']}`. Test 33 runs the golden path twice, once per visibility, and
the choice reaches the gateway:

| `workloadDetails.endpoints.http.visibility` | Workload / ReleaseBinding | Gateway `/<component>-http/greeter/greet` |
|---|---|---|
| `["external"]` (the form default) | `status.endpoints[0].externalURLs.http` = `{host: development-default.openchoreoapis.localhost, path: /ss-ext-http, port: 19080, scheme: http}` | 200 |
| `["project"]` | no `externalURLs` key at all | 404 |

## Helper and test

`tests/lib/console.sh` (sourced) wraps this: `console_login` exports
`CONSOLE_TOKEN` and `OC_TOKEN`; `console_run <templateRef> <values-json>`
runs a template with the secret and polls up to 180 s.
`tests/acceptance/31-console-http-service.sh` proves the golden path and
deletes what it creates in an EXIT trap (Component `ss-http`, Workload
`ss-http-workload`, probe pod). Deleting a Component with
`kubectl delete component <name> -n default --wait=true` removes the
Component, its ReleaseBinding and pods; the console catalog entry then
disappears on the next sync (up to 5 min), so tests must not depend on that.
`tests/acceptance/33-console-visibility.sh` uses the same helper to create two
Components (`ss-ext` external, `ss-prj` project) and proves only the external
one is routed by the gateway; it deletes both in an EXIT trap. The `Workload`
CRD keeps `spec.endpoints` as a map keyed by endpoint name, so the visibility
check reads `{.spec.endpoints.http.visibility}` (the ReleaseBinding *status*
`endpoints` is a list with a `name`).

## Secret env var chosen in the form

The form lists a namespace's SecretReferences and writes
`{"name":"X","valueFrom":{"secretKeyRef":{"name":"<SecretReference>","key":"<secretKey>"}}}`
(`WorkloadDetailsField.tsx` v1.3.4, `handleEnvVarModeChange`). **But the OpenChoreo
API's EnvVar DTO takes `key`, not `name`** (measured 2026-12-12 on v1.3.4): a
scaffolder values JSON with `name` arrives at the Workload as
`"env":[{"key":"", "valueFrom":{...}}]`, the ReleaseBinding render then fails
(`ExternalSecret ... spec.data[0].secretKey ... should be at least 1 chars long`)
and the ReleaseBinding never goes Ready. The scaffolder payload must therefore
use `{"key":"X","valueFrom":{...}}`; test 34 does. (The action
`openchoreo:component:create` only logs Workload-creation failures and the task
still reports completion, so this surfaces later, at the ReleaseBinding wait.)
Test 34 proves the whole path: the developer needs only a SecretReference the
platform team made. `platform/samples/secrets/console-secretreference.yaml`
(SecretReference `console-secret`, `secretKey: token`, `remoteRef: {key:
console-secret, property: value}`) is applied; the value goes to OpenBao at
`secret/console-secret` with `bao kv put` first, then the scaffolder task runs
`template:default/template-http-service` with component `ss-secret` and
`envVars: [{key: "APP_TOKEN", valueFrom: {secretKeyRef: {name:
"console-secret", key: "token"}}}]`; `kubectl exec ... printenv APP_TOKEN` must
equal the random value written. The OpenBao key `console-secret` is
deliberately separate from test 22's `demo-secret`, since parallel suites once
overwrote the shared key (M2 fact). Test 34 also covers the ESO backoff gotcha:
if the pod sits in `CreateContainerConfigError`, the ExternalSecret
(`-l openchoreo.dev/component=ss-secret`) is force-synced
(`kubectl annotate externalsecret ... force-sync=$(date +%s) --overwrite`) and
waited again; cleanup deletes Component `ss-secret`, Workload
`ss-secret-workload` and SecretReference `console-secret`, leaving
`demo-secret` alone.

## Distinct titles

Upstream `CtdToTemplateConverter.ts` (openchoreo/backstage-plugins v1.3.4,
`plugins/catalog-backend-module-openchoreo/src/converters/`, lines 59-61):
`const title = componentType.metadata.displayName || this.formatTitle(componentType.metadata.name);`.
The OpenChoreo API fills `displayName` from the annotation
`openchoreo.dev/display-name` (`AnnotationKeyDisplayName` in
openchoreo `internal/controller/annotations.go` v1.3.4, line 17). Measured
2026-12-12: with the annotation applied, the catalog titles read
`Golden path: Worker`, `Golden path: Cronjob`, `Golden path: Web frontend`,
`Golden path: HTTP service` (`GET /api/catalog/entities/by-name/template/default/template-<type>`).
Ours and the upstream `template-worker` were both titled `Worker`. Each of
our four ComponentTypes now carries the annotation
`openchoreo.dev/display-name: "Golden path: <Type>"`; test 32 polls the
catalog (`GET /api/catalog/entities/by-name/template/default/template-<type>`,
`.metadata.title`, up to 330 s because of the 5 min sync) for the prefix.

## Postgres from the console

Template `template:openchoreo-cluster/template-resource-postgres` has two
pages, `Resource Metadata` (required `project_namespace`, `resource_name`) and
`Postgres Details` (`parameters`, schema `database` default `appdb`, `initSQL`
default empty). Measured 2026-12-12:
`GET /api/catalog/entities/by-name/template/openchoreo-cluster/template-resource-postgres`,
`.spec.parameters`, `.spec.steps`. Its one step is `openchoreo:resource:create`
with `typeKind: ClusterResourceType`, `typeName: postgres`.

Test 35 sends `{project_namespace:{namespace_name:"default",project_name:"default"}, resource_name:"ss-db", parameters:{}}`
through `console_run`. Measured (test 35, 2026-12-12): the task completes,
`resource/ss-db` exists in `default` with type `ClusterResourceType/postgres`
and reaches Ready, in about 45 s for the whole test.

**The task creates only the Resource, no binding.** Measured (test 35 and a
manual `kubectl get resourcereleasebinding -n default`): after the task,
`ss-db` has `status.latestRelease` but there is no ResourceReleaseBinding and
no database pod. The console creates the binding in the Resource's
Environments tab: `ResourceSetupDetailPane.tsx` has the button
`Configure & Deploy` (v1.3.4, read not run), and the binding itself is written
by `PUT /api/openchoreo/update-resource-release-binding`
(`plugins/openchoreo-backend/src/router.ts` v1.3.4 line 1093-1094; the service
`EnvironmentInfoService.updateResourceReleaseBinding` GETs
`<resource>-<environment>` and creates the binding on 404). That route needs
the extra header `x-openchoreo-token: $OC_TOKEN`
(`OPENCHOREO_TOKEN_HEADER = 'x-openchoreo-token'`,
`packages/openchoreo-auth/src/types.ts` line 55 v1.3.4); without it it answers
401. Test 35 sends the same PUT (`{resourceName, projectName, namespaceName,
environment:"development", releaseName:<status.latestRelease.name>}`) and
`ss-db-development` goes Ready; the pod `r-ss-db-development-*` runs under Pod
Security `baseline` (measured, test 35). The click path in the browser was not
tested; only the HTTP call behind it.

### Can a developer wire it to a component from the console?

Not verified. The create form cannot: the `openchoreo:component:create`
action has no dependency input (see top). By source reading only, not tried
in a browser: the component's Workload editor has a Dependencies tab
(upstream v1.3.4
`plugins/openchoreo/src/components/Environments/Workload/WorkloadEditor/WorkloadEditor.tsx`
line 71 `{ id: 'dependencies', label: 'Dependencies' },`, line 462
`const addResourceDependency = (ref: string): number => {`). What works today
(test 20): the platform team adds `dependencies.resources` to the Workload, as
in `platform/samples/postgres/dbdemo.yaml`.

Test 35 deletes the binding and the Resource in its EXIT trap and waits (max
180 s) until the StatefulSet, Service, ConfigMaps and Secret labelled
`openchoreo.dev/resource=ss-db` are gone.
