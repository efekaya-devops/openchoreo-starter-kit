# Endpoint visibility

`visibility` on a Workload endpoint is a list of extra scopes. Every endpoint is
always reachable inside its own project. Values: `project`, `namespace`,
`internal`, `external`.

## Matrix (proved by `tests/acceptance/18-endpoint-visibility.sh`)

Providers: `hello` = `external`, `vis-project` = `project`, `vis-namespace` =
`namespace` (`platform/samples/visibility/`). Gateway column: curl to
`http://development-default.openchoreoapis.localhost:19080/<component>-http/greeter/greet`.
Pod columns: curl from a probe pod in the project's development namespace.

| visibility | HTTPRoute created | via gateway | same-project pod | other-project pod |
|------------|-------------------|-------------|------------------|-------------------|
| `external` (hello) | yes | 200 | 200 | blocked |
| `project` (vis-project) | no | 404 | 200 | blocked |
| `namespace` (vis-namespace) | no | 404 | 200 | 200 |
| `internal` | not available here | - | - | - |

"Other-project pod" is a pod in project `other` (`platform/projects/other.yaml`);
blocked = timeout, no answer. "HTTPRoute created" is inferred by the test from
the gateway answering 404 (no route); it does not list HTTPRoutes. Observed
manually on 2026-12-12 with `kubectl get httproute -A`: only `hello-http`
exists, nothing for `vis-*`.

## Where the gateway route comes from

The `service` ClusterComponentType renders an HTTPRoute only for endpoints that
include `external` (or `internal`). `project` and `namespace` render none, so
the gateway answers 404.

## Who may reach the pod

The platform creates NetworkPolicy `openchoreo-<component>` (ingress only):

- all endpoint ports: `from podSelector: {}` = same namespace (same project and
  environment).
- ports of `namespace` endpoints: also `namespaceSelector` with
  `openchoreo.dev/namespace=<control-plane ns>` and
  `openchoreo.dev/environment=<env>` = every project of that namespace.
  Observed manually on 2026-12-12: `kubectl get networkpolicy openchoreo-vis-namespace -n <ns> -o json | jq .spec.ingress`.
- ports of `external`/`internal` endpoints: the gateway (system components).

The `hello` row "other-project pod: blocked" shows that `external` opens the
gateway, not other projects' pods.

## `internal`

Not usable in this install: the `service` type requires
`gateway.ingress.internal` and the ClusterDataPlane only has the external
gateway (`kubectl get clusterdataplane default -o json | jq .spec.gateway`).
It is documented, not tested.

## Test notes

Probe pods are long-lived (`sleep 300`), waited Ready, then 20 s before
`kubectl exec curl` (k3s kube-router admits a new pod IP late). They are deleted
in an EXIT trap with `--now`. The `vis-*` components stay running after the
test, 100m CPU request each; the k3d node is nearly CPU-full, so a Pending pod
would fail test 00.
