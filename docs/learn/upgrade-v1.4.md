# What v1.4 breaks: exploration on v1.4.0-m.3

Goal: know what the coming OpenChoreo v1.4 (OpenRiti) breaks for this repo before the
upgrade, so the upgrade work can be planned from facts. Tested: the full 40-test acceptance
suite against a fresh install of the prerelease `v1.4.0-m.3` (2026-11-24, upstream
[release](https://github.com/openchoreo/openchoreo/releases/tag/v1.4.0-m.3)). Nothing in the
platform was changed; this is a measurement.

Every claim carries its source: **measured** (command or test run on 2026-12-12), **upstream**
(file or PR at tag `v1.4.0-m.3`), or **not tested**.

## Setup (measured 2026-12-12)

- Clusters `openchoreo` and `openchoreo-prod` stopped
  with `k3d cluster stop` (needed: a third full install does not fit the 10 GiB VM, and the
  stopped clusters' ports would clash). Colima VM unchanged: 10 GiB, 4 CPU.
- Upstream script of the tag, unmodified:
  `curl .../openchoreo/v1.4.0-m.3/install/k3d/k3d-install.sh`, run as
  `KUBECONFIG=~/.kube/k3d-oc14.yaml bash k3d-install.sh --cluster-name oc14 --with-build --with-observability --version 1.4.0-m.3`.
  Exit 0; the four planes were installed (`helm ls -A`: every `openchoreo-*` chart is
  `1.4.0-m.3`; helm release times 22:54:58 to 22:58:56, so the install takes about 4 to 5 minutes
  with images pulled; all pods Running a minute or two later).
- Then `platform/base/` (server-side apply), `platform/projects/`, `platform/golden-paths/`
  with the `oc14` kubeconfig, then the tests one by one, each under `timeout 300`.
- `--version 1.4.0-m.3` is accepted: the script maps `X.Y.Z-suffix` to git ref `vX.Y.Z-suffix`
  ([k3d-install.sh L115 at the tag](https://github.com/openchoreo/openchoreo/blob/v1.4.0-m.3/install/k3d/k3d-install.sh#L115)).
- Restored afterwards: `k3d cluster delete oc14`, both clusters started, `make up-prod`
  (rc 0, prod agent connected), tests 00, 25 and 26 pass (see "Restore" below).

## Per-test matrix

Result is the final result on `oc14`. "Run 1" is the first full pass; tests that failed there
for resource reasons were run again after lowering the OpenSearch CPU request (see Break 5), and
test 40 was run again without the stopped prod cluster's kubeconfig (see its row).

| Test | Result | Why / first failure line (measured, `tests/acceptance/NN-*.sh`) |
|---|---|---|
| 00 planes healthy | PASS | all pods Running |
| 01 make up idempotent | PASS (vacuous) | `cluster openchoreo exists: skipping install`: `make up` looks at the stopped main cluster, so it says nothing about 1.4 |
| 02 smoke | PASS | console, API and admin login at the same URLs |
| 03 sample component | PASS | hello-development Ready in 20 s |
| 04 sample reachable | PASS | HTTP 200 via gateway on 19080 |
| 05 promote staging | PASS | |
| 06 promote production | PASS | production Environment is on the `default` plane here (no prod plane on oc14) |
| 07 build buildpacks | PASS | WorkflowRun built and pushed an image in 102 s |
| 08 deploy built image | PASS | |
| 09 platform manifests | FAIL | run 1: `x509: certificate signed by unknown authority` (Makefile hard-codes `~/.kube/k3d-openchoreo.yaml`, which points at `0.0.0.0:6550`, and oc14 had taken that port). With `MAKEFLAGS=KUBECONFIG=...` to reach oc14: `The Environment "production" is invalid: spec: Invalid value: dataPlaneRef is immutable once set` |
| 10 drift | FAIL | same `dataPlaneRef is immutable once set`: the install creates Environment `production` on `default`, `platform/base` wants `prod`. Same reason as 09 and 26, not a 1.4 behaviour |
| 11 logs and metrics | PASS | |
| 12 alert fires | PASS | alert rule fired, 82 s |
| 13 cell isolation | PASS | |
| 14 golden http-service | PASS | |
| 15 golden worker/cronjob | PASS | |
| 16 golden web-frontend | PASS | |
| 17 golden allowlists | PASS | |
| 18 endpoint visibility | PASS | still honoured; apply prints deprecation warnings (Break 2) |
| 19 endpoint dependency | PASS | |
| 20 postgres | PASS | |
| 21 postgres environments | PASS | run 1: killed by the 300 s timeout (CPU, Break 5); run 2: 9 s |
| 22 secrets | PASS | run 1: `timed out waiting for the condition on releasebindings/secretdemo-development`, pod Pending `Insufficient cpu` (measured with `kubectl describe pod`); run 2: 45 s |
| 23 mcp read | PASS | |
| 24 agent read-only | PASS | |
| 25 second data plane | FAIL | `clusterdataplanes.openchoreo.dev "prod" not found`: oc14 has no prod plane. Recorded, not fixed |
| 26 multi-cluster promotion | FAIL | `environment/production is on data plane 'default', want 'prod'`. Recorded, not fixed |
| 30 timed rebuild (static) | PASS | |
| 31 console http-service | FAIL | `timed out waiting for the condition on releasebindings/ss-http-development`. Cause: Break 1 |
| 32 console golden paths | FAIL | worker and cronjob pass; `ss-web-frontend-development` never Ready. Cause: Break 1 |
| 33 console visibility | FAIL | `releasebindings/ss-ext-development` never Ready. Cause: Break 1 |
| 34 console secret env | FAIL | `releasebindings/ss-secret-development` never Ready. Cause: Break 1 |
| 35 console postgres | PASS | Resource `ss-db` created from the console, Ready in 48 s |
| 36 new namespace | PASS | |
| 37 migrate workload | PASS | run 1: failed (CPU), run 2: 104 s |
| 38 migrate with secret | PASS | run 1: failed (CPU), run 2: 228 s |
| 39 golden security | PASS | run 1: `gp-http-development not Ready within 180s` (CPU); run 2: 56 s. The 1.4 default ComponentTypes no longer mount a token either (Break 6); our hardened types still run |
| 40 pod security | PASS (variant) | run 1: `The connection to the server 0.0.0.0:6551 was refused`, the test's optional prod check hits the stopped prod cluster (the dev-plane part had passed). Re-run with `HOME` pointing at a directory without `.kube/k3d-openchoreo-prod.yaml`: PASS |
| 41 install profile (static) | PASS | but pins `--version 1.3.4` (`make -n up`), so it must change with the profile |
| 42 release dry run (static) | PASS | |

Totals (40 tests): **32 PASS** (of which 01, 30, 41 and 42 are static or vacuous, 5 needed the
CPU fix to pass: 21, 22, 37, 38, 39, and 1 needed the prod-less `HOME`: 40), **8 FAIL**, **0
skip**. The 8 failures split into two groups:

- 09, 10, 25, 26: oc14 has no prod plane and the install already created Environment
  `production` on `default`. Not caused by 1.4 (inferred: `scripts/move-production-env.sh`
  exists for the same reason on 1.3.4; not re-measured on 1.3.4 in this run).
- 31, 32 (web-frontend), 33, 34: a 1.4 break (Break 1). Evidence that 1.3.4 is fine:
  after the restore, test 31 passes on the main cluster (measured).

## Breaking changes

### 1. The console no longer puts endpoints on the Workload it creates (blocks tests 31-34)

- Measured: the scaffolder task for `template:default/template-http-service` completes, but the
  Workload it creates has no `spec.endpoints`
  (`kubectl get workload dbg-http-workload -o yaml`), although the request carried
  `workloadDetails.endpoints` (Backstage log shows it in "Creating component with parameters").
  The ReleaseBinding then fails with `RenderingFailed ... Service components must have at least
  one endpoint` (the validation in our `http-service` and upstream's `service`). No Endpoint
  object is created either (`kubectl get endpoints.openchoreo.dev -A`: none).
- Measured, variants that did not help: `protocol: HTTP` instead of `type: HTTP`; without
  `visibility`; adding annotation `openchoreo.dev/legacy-endpoints: "true"` to our
  `http-service` ComponentType; creating from upstream's own `template:openchoreo-cluster/template-service`
  (its `service` type already has that annotation). Every variant gave a Workload without endpoints.
- Upstream: the portal now treats Endpoints as the way to expose a component, and the
  ComponentType decides the form: annotation `openchoreo.dev/legacy-endpoints: "true"` gives the
  old workload endpoint editor, `allowedEndpoints` gives the Endpoints form, neither gives no
  form ([PR 5539](https://github.com/openchoreo/openchoreo/pull/5539), which refers to
  `openchoreo/backstage-plugins PR 931`). The scaffolder action is in the portal image, not in this repo.
- Not tested: the portal UI in a browser (only the scaffolder API that `tests/lib/console.sh`
  uses), so what the real Create form sends for endpoints is not known. Root cause is not proven.
- Effect: M3 self-service (docs/learn/self-service.md) breaks for every type that needs an
  endpoint (http-service, web-frontend); worker, cronjob and Postgres still work (tests 32 partly, 35).

### 2. Workload endpoint `visibility` and `type` are deprecated, still honoured

- Measured: test 18 passes (project, namespace and external visibility behave as before).
  Applying a Workload prints, per endpoint:
  `Warning: spec.endpoints[http].type is deprecated; use spec.endpoints[http].protocol` and
  `Warning: spec.endpoints[http].visibility is deprecated; expose the endpoint through an Endpoint, whose spec.visibility carries it`
  (8 of each across the run). It warns; it does not reject.
- Upstream: `visibility` is "Deprecated ... Still honored by ComponentType templates that read
  it" and `protocol` replaces `type`, the webhook keeps the two equal
  ([workload_types.go L119-141](https://github.com/openchoreo/openchoreo/blob/v1.4.0-m.3/api/v1alpha1/workload_types.go#L119-L141),
  [PR 5383](https://github.com/openchoreo/openchoreo/pull/5383)). Measured: the CRD on 1.3.4 has
  `type` and `visibility` only; on m.3 it has `protocol` too.
- Effect: all samples, golden-path ComponentTypes and `scripts/migrate-workload.sh` still work;
  they produce warnings. Our own ComponentTypes read `workload.endpoints` and so keep working.

### 3. A new Endpoint API (CRD group and versions unchanged)

- Measured (`kubectl api-resources --api-group=openchoreo.dev`, `oc14` vs the 1.3.4 main cluster):
  group `openchoreo.dev`, every CRD still `v1alpha1` (served and stored); 37 CRDs became 43. New
  kinds: `ClusterEndpointType`, `EndpointType`, `Endpoint`, `EndpointRelease`,
  `EndpointReleaseBinding`, `ReleaseLine`. No kind was removed or renamed in the list.
- Measured (`kubectl explain endpoints.spec --api-version=openchoreo.dev/v1alpha1`): required
  `backendRefs`, `owner`, `type` (a ref to an EndpointType or ClusterEndpointType) and
  `visibility`; optional `autoDeploy`, `parameters`, `schema`. EndpointType has `resources`
  (the routing manifests), `parameters`, `environmentConfigs`, `urls`.
- Measured: the install ships no EndpointType and no ClusterEndpointType
  (`kubectl get clusterendpointtypes,endpointtypes -A`: none), so something must provide one
  before `allowedEndpoints` can be used.
- Upstream: ComponentType gets `allowedEndpoints` (a list of `protocols` + `ref` + `default`);
  measured on the CRD. Release lines ([PR 5162](https://github.com/openchoreo/openchoreo/pull/5162))
  and Endpoints ([PR 5364](https://github.com/openchoreo/openchoreo/pull/5364), API/MCP/occ
  [PR 5369](https://github.com/openchoreo/openchoreo/pull/5369)) are the new surface. ReleaseBinding
  lists a new `MODE` column (`Manage`; observe mode,
  [PR 5434](https://github.com/openchoreo/openchoreo/pull/5434)), measured.
- The Go enum rename `EndpointType` to `EndpointProtocol`
  ([PR 5349](https://github.com/openchoreo/openchoreo/pull/5349)) is Go-only; JSON and CRD
  schema are unchanged (upstream). It matters only to code that imports the Go types; we do not.
- Not tested: creating an Endpoint, `allowedEndpoints`, release lines, observe mode.

### 4. Helm repo and container registry moved to `cr.openchoreo.dev`

- Upstream: `chore: migrate helm repo and container registry`
  ([PR 4898](https://github.com/openchoreo/openchoreo/pull/4898)) changes `ghcr.io/openchoreo` to
  `cr.openchoreo.dev/openchoreo`. The script default is
  `HELM_REPO="${OPENCHOREO_HELM_REPO:-oci://cr.openchoreo.dev/openchoreo/helm-charts}"`
  ([k3d-install.sh L27](https://github.com/openchoreo/openchoreo/blob/v1.4.0-m.3/install/k3d/k3d-install.sh#L27)).
- Measured: all 15 distinct OpenChoreo images in the cluster come from `cr.openchoreo.dev/openchoreo`.
  The old path still works today: `helm show chart oci://ghcr.io/openchoreo/helm-charts/openchoreo-control-plane --version 1.4.0-m.3`
  and `--version 1.3.4` both pull, and so does `cr.openchoreo.dev/...` for `1.3.4`. The sample
  images `ghcr.io/openchoreo/samples/...` pulled fine (tests 03 and 04 pass with `hello`).
- Effect: `scripts/install/prod-dataplane.sh` hard-codes `HELM_REPO="oci://ghcr.io/..."`; it keeps
  working while ghcr keeps the charts (not guaranteed). Move it to `cr.openchoreo.dev` with the
  version bump. Sample manifests under `platform/samples/` reference `ghcr.io/openchoreo/samples`:
  not guaranteed forever, not tested beyond today.

### 5. The install script is bigger: our one patch is still needed, more pins to re-vendor

- Measured: with the unmodified script, `opensearch-master-0` requests 1 CPU and the node's CPU
  requests reached 3905m of 4 CPU (97%) with the sample components running. 5 tests failed in
  run 1 with Pending pods or timeouts (21, 22, 37, 38, 39; Pending shown for test 22's pod, the rest pass after the fix) (`Insufficient cpu`); `helm upgrade observability-logs-opensearch
  ... --reuse-values --set openSearch.resources.requests.cpu=200m` (the value `PATCHES.md`
  describes) fixed them. The value path still exists in chart `observability-logs-opensearch` 0.8.3.
- Upstream diff 1.3.4 to m.3 of `k3d-install.sh` (measured with `diff`): kgateway `v2.3.1` to
  `v2.3.11` (L13), observability module versions (logs 0.8.3, traces 0.10.0, metrics 0.9.4,
  events 0.3.0), a new `finops-opencost` 0.3.0 module (L524), a new ExternalSecret
  `opensearch-traces-users`, `secretStoreRef` on the observability secrets, new flags
  `--with-portal`/`--without-portal` ([PR 5200](https://github.com/openchoreo/openchoreo/pull/5200),
  needs 1.4.0 or later), Thunder portal values, and the two repo variables above.
- Effect: re-vendor `scripts/install/install.sh` and re-apply the OpenSearch CPU patch;
  `scripts/install/prod-dataplane.sh` pins `KGATEWAY_VERSION="v2.3.1"`, `OC_VERSION="1.3.4"`
  and its own chart versions, and must follow. Total memory is unchanged within noise: see
  "Memory".

### 6. Default ComponentTypes: dedicated ServiceAccount without token, `legacy-endpoints`

- Measured: the shipped ClusterComponentTypes (`service`, `web-application`, `worker`,
  `scheduled-task`) render a ServiceAccount per component with `automountServiceAccountToken:
  false` ([PR 5170](https://github.com/openchoreo/openchoreo/pull/5170), upstream) and `service`
  carries `openchoreo.dev/legacy-endpoints: "true"`
  ([PR 5539](https://github.com/openchoreo/openchoreo/pull/5539)). Our golden-path types already
  render no token; test 39 passes.
- Effect: apps that need the in-cluster token need a custom type or trait (upstream note in PR 5170).
  Our samples do not.

### 7. Things that hard-code the main cluster (found while running, not a 1.4 break)

- `Makefile` sets `export KUBECONFIG := $(HOME)/.kube/k3d-openchoreo.yaml` unconditionally, so
  tests 01 and 09 (which call `make`) ignore the `KUBECONFIG` you pass. `scripts/check-memory.sh`
  reads the container `k3d-openchoreo-server-0` and tests 21, 25, 26, 40 read
  `~/.kube/k3d-openchoreo-prod.yaml`. This matters to any second install such as `oc14`.
- Measured hazard: while `oc14` ran, its API server took host port 6550, the port the main
  kubeconfig points at. The cluster's certificate stopped it (the x509 error in test 09); it
  would not if both used the same CA.

## Console, endpoints, memory

### Console and the Create page (measured)

- URL unchanged: `http://openchoreo.localhost:8080` (install output; `curl` returns 200); API
  `http://api.openchoreo.localhost:8080` returns 200; login `admin@openchoreo.dev` / `Admin@123`.
- `tests/lib/console.sh` needs no change: `console_login` produced both tokens on 1.4, and
  `/api/scaffolder/v2/tasks` accepted the tasks. Our template refs
  (`template:default/template-http-service`, ...) are unchanged. Not tested: the pages in a browser.
- Create page templates: the catalog (`/api/catalog/entities?filter=kind=template`) lists 26
  on m.3 and **the same 26 on the restored 1.3.4 main cluster** (diff is empty), after the Backstage
  restart noted under "Restore":
  - `default`: our four `Golden path: ...` (cronjob, http-service, web-frontend, worker) and 14
    `create-openchoreo-*` (clustercomponenttype, clusterprojecttype, clusterresourcetype,
    clustertrait, clusterworkflow, componenttype, componentworkflow, deploymentpipeline,
    environment, namespace, notification-channel, projecttype, resourcetype, trait);
  - `openchoreo-cluster`: `template-project-default`, `template-resource-nats`,
    `template-resource-postgres`, `template-resource-valkey`, `template-scheduled-task`,
    `template-service`, `template-web-application`, `template-worker`.

### Workload endpoint visibility (measured)

Still works, only warns: see Break 2. New home for the same intent is `Endpoint.spec.visibility`
(Break 3); not tested.

### Memory (measured, `docker exec k3d-oc14-server-0 grep -E 'MemTotal|MemAvailable' /proc/meminfo`)

oc14 alone, all 49 pods Running right after the install: `MemAvailable: 4814232 kB` (4701 MiB) of
`MemTotal: 10161612 kB`; `docker stats`: server container 6.013 GiB (62%); `kubectl top node`
6199 Mi (62%). After the whole test run (68 pods, leftovers of the tests): `MemAvailable:
3910644 kB` (3819 MiB). For reference, the 1.3.4 main cluster measured 6.204 GiB in
docs/learn/multi-cluster.md. So v1.4.0-m.3 is no bigger than 1.3.4 at rest, and a second full
install still does not fit beside the first. CPU requests are the tighter limit (Break 5).
Not tested: 1.4 plus a second (prod) cluster, and a build running next to both.

## Not tested

- An in-place upgrade 1.3.4 to 1.4 (this was a fresh install on a throwaway cluster; the VM has
  no room for a second cluster to rehearse it next to main). Whether CRDs, the `production`
  Environment and existing ReleaseBindings survive `helm upgrade` is unknown.
- Multi-cluster on 1.4 (`platform/multicluster/values-cp-gateway.yaml`, prod plane, tests 25/26 with
  a real prod). Upstream's values.yaml at the tag still has a `tlsRoute:` key
  ([L4192](https://github.com/openchoreo/openchoreo/blob/v1.4.0-m.3/install/helm/openchoreo-control-plane/values.yaml#L4192)),
  but the parent key and our override were not tried.
- The portal UI in a browser; Endpoint creation; `allowedEndpoints`; release lines; observe mode.
- Anything after m.3: v1.4 GA is expected January 2027 (upstream README), the project moves
  to a new GitHub org with it. Re-measure on the final tag.

## Proposed work for the upgrade

1. **Re-vendor install.sh for the GA tag** (profile `OPENCHOREO_VERSION`, `PATCHES.md`, OpenSearch
   CPU patch, `prod-dataplane.sh` versions and `cr.openchoreo.dev`, test 41's `--version` check).
2. **Console endpoints on 1.4** (fixes tests 31-34): find out what the portal sends, then either
   ship an EndpointType/ClusterEndpointType and `allowedEndpoints` on our golden-path types, or
   mark them legacy; update `tests/acceptance/31-34`, `docs/learn/self-service.md`. Highest value.
3. **Move endpoints off the Workload** (`type` to `protocol`, `visibility` to Endpoint) in
   `platform/samples/`, golden-path types and `scripts/migrate-workload.sh`; keep tests 18/19 green.
4. **Multi-cluster on 1.4**: run `make up-prod` and tests 09, 10, 25, 26 with a real prod plane; check
   the cluster-gateway override and the `production` Environment flow.
5. **In-place upgrade rehearsal**: stop prod, helm-upgrade a copy of the 1.3.4 cluster, record
   what breaks (CRD conversion, bindings), write the runbook.
6. **Make scripts cluster-agnostic**: `KUBECONFIG` and container name from the profile instead of
   `Makefile`/`check-memory.sh` constants, so a throwaway second install (like `oc14`) needs no
   workarounds and cannot share a port with main.
7. **Restore runbook**: add the Backstage restart to docs/learn/multi-cluster.md (see below).

## Restore (measured 2026-12-13)

- `k3d cluster delete oc14`; `k3d cluster start openchoreo`, `k3d cluster start openchoreo-prod`;
  `make up-prod` (rc 0, "ok: clusterdataplane/prod connected"); tests 00, 25 and 26 pass (output
  in the PR body).
- Extra step found: after the restart the main cluster's Backstage catalog listed only 14 templates
  (no `template-http-service`), so the console tests would fail until `kubectl -n
  openchoreo-control-plane rollout restart deploy/backstage`; afterwards 26 templates and test 31
  passes. Cause not investigated (the log shows `Failed to fetch clusterdataplane default` right
  after the start).
- The full `make acceptance` was not re-run after the restore (about 15 minutes); tests 00, 25, 26
  and 31 were.
