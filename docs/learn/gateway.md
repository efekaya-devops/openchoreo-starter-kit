# Gateway

How a deployed service becomes reachable at its environment URL, verified on
the k3d cluster (kubeconfig `~/.kube/k3d-openchoreo.yaml`).

## Route provisioning

With `autoDeploy: true`, once the development ReleaseBinding (`hello-development`)
is Ready the platform creates an `HTTPRoute` (gateway.networking.k8s.io, v1) in
a per-binding namespace named `dp-<project>-<component>-<environment>-<hash>`
(e.g. `dp-default-default-development-f8e58905`), labelled
`openchoreo.dev/component=hello`. Useful fields (`kubectl explain`):

- `spec.hostnames[0]`: `<environment>-<project>.openchoreoapis.localhost`
  (e.g. `development-default.openchoreoapis.localhost`).
- `spec.rules[0].matches[0].path.value`: `/<component>-<endpoint>`
  (e.g. `/hello-http`, PathPrefix; the endpoint name comes from the
  Workload's `endpoints` map key).
- `spec.parentRefs`: the `gateway-default` Gateways in the
  control/data/observability planes (class `kgateway`), all `PROGRAMMED: True`.

## Reaching the service

The data-plane Service `gateway-default` in `openchoreo-data-plane` is a
LoadBalancer with one port named `listener-<port>` (**19080** for services).
Port **8080** (`openchoreo-control-plane`) is the console/API, not services.

```
curl http://development-default.openchoreoapis.localhost:19080/hello-http/greeter/greet
# -> HTTP 200, body "Hello, Stranger!"
```

Full URL = `http://<hostname>:<gateway-port><route-path>/<service-path>`.
The same route serves every environment via its own hostname
(`staging-default…`, `production-default…`) once the matching ReleaseBinding
exists.

## Test

`tests/acceptance/04-sample-reachable.sh` applies the sample manifests, waits
for the binding and the HTTPRoute, resolves host/path/port with jsonpath (no
hardcoded hashes), and requires HTTP 200 from the greet endpoint.

## Cleanup

`kubectl delete releasebinding hello-staging hello-production -n default` then
`kubectl delete component hello -n default` removes the Workload's release,
the development binding and the routes.