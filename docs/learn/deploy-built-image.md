# Deploying a built image

Path from a WorkflowRun to a running workload, measured on k3d:

`Component` (`autoDeploy: true` + `spec.workflow`) → build → `Workload
built-workload` (image only) → `ComponentRelease built-7f94786bfb` →
`RenderedRelease built-development` → `ReleaseBinding built-development`
→ `Deployment built-development-<hash>` in `dp-default-default-
development-<hash>` → gateway endpoint.

Field names confirmed with `kubectl explain component.spec` /
`componentrelease.spec` (and `kubectl api-resources --api-group=
openchoreo.dev` for the kinds).

## Facts that matter when reading the result

- **`Workload` has no `.status`.** It is the build's output descriptor:
  `spec.container.image` is all there is. Proof of a build is that image
  starting with `host.k3d.internal:10082/` (the k3d local registry, tag
  `v1-<hash>`). Never wait for readiness on it.
- **Readiness lives on the ReleaseBinding**: conditions
  `ConnectionsResolved`, `ResourceDependenciesReady`, `ReleaseSynced`,
  `ResourcesReady` ("Primary workload Deployment and all supporting
  resources are ready") and `Ready`, all `True` here.
- **The rendered Deployment** is named `<releasebinding>-<hash>` and is
  labelled `openchoreo.dev/component`, `/environment`, `/project`,
  `/rendered-release-name`. Waiting on
  `-l openchoreo.dev/component=built,openchoreo.dev/environment=development`
  is how test 08 finds it.
- **One dp namespace per project+environment** holds every Component's
  workload (`hello-*` and `built-*` share
  `dp-default-default-development-f8e58905`). Filtering by namespace alone
  is ambiguous, so always filter by the component label, and never trust
  `items[0]` of an unlabelled `kubectl get` in that namespace.
- **The public endpoint is in `.status.endpoints[]`** of the
  ReleaseBinding: `name` (from the workload descriptor, here
  `greeter-api`), `serviceURL` (cluster-local, port 9090) and
  `externalURLs.http` = `{host: development-default.openchoreoapis.
  localhost, port: 19080, path: /built-greeter-api, scheme: http}`.
  The gateway path is `/<endpoint-name>`; the port is the
  `gateway-default` Service port in `openchoreo-data-plane`. Reading the
  URL from here avoids resolving an HTTPRoute at all.
- The greeter answers `GET /greeter/greet` with `Hello, Stranger!`.

## Test shape

`tests/acceptance/08-deploy-built-image.sh` applies
`platform/samples/built/component.yaml`, proves the image came from the
local registry, waits for the 1/1 Ready deployment and the Ready
ReleaseBinding, then curls the endpoint from `.status.endpoints` and
requires HTTP 200. When no image exists yet it delegates to
`tests/acceptance/07-build-buildpacks.sh` rather than duplicating the
WorkflowRun polling. A half-built run would leave an Error pod in
`workflows-default` and break test 00.