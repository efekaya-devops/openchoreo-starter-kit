# Calling another component: workload dependencies

A Workload says which other component it calls under `spec.dependencies.endpoints`.
The platform finds the provider's address and puts it into the container as an
environment variable. Sample: `platform/samples/dependency/caller.yaml`; test:
`tests/acceptance/19-endpoint-dependency.sh`.

## The YAML

The consumer `caller` is a `deployment/worker` (workers have no endpoints of
their own) that calls the existing `hello` service:

```yaml
apiVersion: openchoreo.dev/v1alpha1
kind: Workload
metadata: {name: caller-workload, namespace: default}
spec:
  owner: {componentName: caller, projectName: default}
  container:
    image: "ghcr.io/openchoreo/samples/greeter-service:latest"
    command: [sleep, "3600"]
  dependencies:
    endpoints:
      - component: hello
        name: http            # the provider's endpoint key
        visibility: project
        envBindings:
          address: HELLO_URL
```

Fields per entry (`kubectl explain workload.spec.dependencies.endpoints --recursive`):
`component`, `name`, `visibility`, `envBindings` are required; `project` is
optional and defaults to the caller's project.

## envBindings

Each key is optional; its value is the name of the env var to create.

| key | value injected |
|-----|----------------|
| `address` | `scheme://host:port[/path]` |
| `host` | the provider's service host |
| `port` | the port as a decimal string |
| `basePath` | the URL path |

Only `address` is exercised by the test. For `hello` the value is
`http://hello.dp-default-default-development-f8e58905.svc.cluster.local:9090`
(the test asserts it equals the provider ReleaseBinding's
`status.endpoints[http].serviceURL`, with no path and no trailing slash).
`host`, `port` and `basePath` come from the upstream v1.3.4 source and were not run.

## visibility

Allowed values: `project` (provider in the same project) and `namespace`
(provider anywhere in the namespace; set `project:` to pick another project).
The test uses `project`; `namespace` is from the CRD enum only. The URL used is
the provider's in-cluster `serviceURL`, so the call stays inside the cluster.
The provider and consumer resolve in the same environment: `caller-development`
reads `hello-development`. Keep `caller` in development only; tests 05 and 06
promote just `hello`.

## When the provider is missing

The consumer's ReleaseBinding stays un-synced and no pod is created. Observed
manually on 2026-12-12 with a throwaway worker whose dependency named a
component that does not exist (`kubectl get releasebinding <name> -n default -o json | jq .status`),
then deleted:

```
pendingConnections:
  - {component: nosuchprovider, endpoint: http, namespace: default, project: default,
     reason: "ReleaseBinding not found for component default/nosuchprovider"}
conditions:
  ConnectionsResolved=False  ConnectionsPending  "1 connections pending, 0 resolved"
  Ready=False                ReleaseSynced       "Release is not synced"
```

Once the provider exists and has an `http` endpoint in its status, the
connection resolves by itself (`ConnectionsResolved=True`, reason
`AllConnectionsResolved`) and the Deployment appears.

## Gotchas

- A `deployment/worker` with `dependencies.endpoints` reaches Ready; workers only
  forbid `spec.endpoints` (the component's own), not dependencies. The test proves it.
- Same-namespace pods can reach the provider: its NetworkPolicy allows
  `from: podSelector: {}`. A fresh pod IP needs about 20 s before the first
  call succeeds (k3s kube-router), so the test waits before calling.
- The greeter image is only the carrier: `command: [sleep, "3600"]` replaces
  its entrypoint so the pod stays Running (test 00) and offers `wget`/`printenv`.
