# Component + Workload

Minimal path to a deployed service with the `openchoreo.dev` CRDs, verified on
the k3d cluster (kubeconfig `~/.kube/k3d-openchoreo.yaml`).

## Kinds and required fields (`kubectl explain`)

- `Component.spec`: required `owner` (`projectName`) and `componentType`.
  `componentType.name` is `<workloadType>/<name>`, which for a service is
  **`deployment/service`**, not `service`. (`componentType.kind` is
  `ClusterComponentType`; other types: `deployment/web-application`,
  `deployment/worker`, `cronjob/scheduled-task`.)
- `Workload.spec`: required `owner` (`componentName`, `projectName`) and
  `container` (image, command, args). `endpoints` is a map name → spec
  (`type: HTTP`, `port`, `visibility: [external]`).
- `ReleaseBinding.spec`: required `environment`, `owner`, and `releaseName`
  (for hand-made bindings). Ready state is `status.conditions[type=Ready]`.

## Manifests

`platform/samples/hello/component.yaml` + `workload.yaml`. With
`autoDeploy: true` on the Component, the platform creates everything else by
itself: ComponentRelease `hello-<hash>`, RenderedRelease and ReleaseBinding
**`hello-development`** (~6 s to Ready). Promotion to staging/production =
create a ReleaseBinding yourself with `releaseName` copied from
`hello-development.spec.releaseName`; nothing else.

## Gateway

External endpoints are reachable on gateway **port 19080** (8080 is console/API
only): host `<env>-default.openchoreoapis.localhost`, path
`/<component>-<endpoint>`:

    curl http://development-default.openchoreoapis.localhost:19080/hello-http/greeter/greet
    # -> 200 "Hello, Stranger!"

Find routes with `kubectl get httproute -A -l openchoreo.dev/component=hello`.

## Verify / clean up

    kubectl wait releasebinding/hello-development -n default --for=condition=Ready --timeout=180s
    kubectl delete releasebinding hello-staging hello-production -n default
    kubectl delete component hello -n default   # also removes workload release + routes

Tests are idempotent: `kubectl apply`, never `create`; `make acceptance`
re-runs pass on a cluster that already has `hello`.