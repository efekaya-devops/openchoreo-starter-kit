# Promote to staging

## Flow

1. A Component with `autoDeploy: true` gets a **ComponentRelease** (`hello-<hash>`)
   automatically, plus a development **ReleaseBinding** (`hello-development`) and
   its **RenderedRelease**, all created by the platform, nothing to apply by hand.
2. Promotion = applying one more **ReleaseBinding** for the target environment.
   Required fields (`kubectl explain releasebinding.spec`): `owner.componentName`,
   `owner.projectName`, `environment`; optional but pinned here: `releaseName`
   (the ComponentRelease to deploy, e.g. read from `hello-development`), and
   `state: Active` (enum: `Active`, `Undeploy`).
3. The controller reconciles the binding into a per-environment **RenderedRelease**
   (e.g. `hello-staging`) and the data-plane **HTTPRoute**, then flips the
   binding's `Ready` condition to `True` (~seconds on k3d). No ComponentRelease,
   RenderedRelease or route is ever created by hand.
4. The **DeploymentPipeline** `default` defines the promotion order
   development → staging → production; each step is just the next ReleaseBinding.

## Working manifest

`platform/samples/hello/releasebinding-staging.yaml.tmpl` is rendered by
`tests/acceptance/05-promote-staging.sh` with the releaseName of
`hello-development`, so staging always pins the same release:

```yaml
apiVersion: openchoreo.dev/v1alpha1
kind: ReleaseBinding
metadata: {name: hello-staging, namespace: default}
spec:
  owner: {componentName: hello, projectName: default}
  environment: staging
  releaseName: <releaseName of hello-development>
  state: Active
```

## Verification

- `kubectl wait releasebinding/hello-staging -n default --for=condition=Ready --timeout=180s`
- Gateway host pattern `<env>-default.openchoreoapis.localhost`, port 19080:
  `curl http://staging-default.openchoreoapis.localhost:19080/hello-http/greeter/greet`
  → 200 `Hello, Stranger!`. Production behaves the same with `production-…`.
- Route lookup: `kubectl get httproute -A -l openchoreo.dev/component=hello`
  (one route per binding; pick the one whose hostname starts with `staging`).

## Teardown

`kubectl delete releasebinding hello-staging -n default` (and `hello-production`
if created) removes the staging release, route and RenderedRelease; deleting the
Component removes the development binding too.