# Promotion between Environments

## Mechanism

Promotion is **one ReleaseBinding per environment**, all pinning the same
**ComponentRelease**. Nothing else is created by hand: no ComponentRelease,
no RenderedRelease, no route.

1. A Component with `autoDeploy: true` gets a ComponentRelease (`hello-<hash>`)
   plus the development ReleaseBinding (`hello-development`) and its
   RenderedRelease, all created by the platform.
2. Promoting to another environment = applying a ReleaseBinding for that
   environment with `spec.releaseName` set to the **same** ComponentRelease
   (e.g. read from `hello-development` or `hello-staging`) and `state: Active`.
3. The controller reconciles each binding into its own per-environment
   RenderedRelease (`hello-production`) and HTTPRoute, then flips the
   binding's `Ready` condition to `True` (~seconds on k3d).
4. The **DeploymentPipeline** `default` encodes the order
   development → staging → production; each step is just the next binding.

## ReleaseBinding fields (`kubectl explain releasebinding.spec`)

- `environment` (string, **required**): target environment name.
- `owner` (Object, **required**): `componentName` + `projectName`.
- `releaseName` (string): ComponentRelease to bind; with `autoDeploy` the
  controller handles it, so pin it explicitly for promotions.
- `state` (string): enum `Active` | `Undeploy` (Undeploy removes resources
  from the data plane).
- `componentTypeEnvironmentConfigs`, `traitEnvironmentConfigs`: optional
  per-environment overrides (not used here).

## Verified (k3d, 2026-12-11)

- `hello-development`, `hello-staging`, `hello-production` all pin
  `hello-86bdf56c48`, the same ComponentRelease in every environment.
- Production binding reaches `Ready` in seconds; gateway host
  `production-default.openchoreoapis.localhost:19080` returned 200 on
  `/hello-http/greeter/greet` (same pattern as staging).
- Route lookup: `kubectl get httproute -A -l openchoreo.dev/component=hello`
  (one route per binding; pick the hostname starting with the environment).

## Promotion manifest

```yaml
apiVersion: openchoreo.dev/v1alpha1
kind: ReleaseBinding
metadata: {name: hello-production, namespace: default}
spec:
  owner: {componentName: hello, projectName: default}
  environment: production
  releaseName: <.spec.releaseName of hello-development>
  state: Active
```

## Verification

- `kubectl wait releasebinding/hello-production -n default --for=condition=Ready --timeout=180s`
- Name-match assertion in `tests/acceptance/06-promote-production.sh`:
  `.spec.releaseName` of `hello-production` == `hello-staging` ==
  `hello-development`.

## Teardown

`kubectl delete releasebinding hello-staging hello-production -n default`
removes their releases, routes and RenderedReleases; deleting the Component
removes the development binding too.