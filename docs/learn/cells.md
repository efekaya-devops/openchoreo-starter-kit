# Cells: a Project is an isolated unit

An OpenRiti Project is a cell. Each Project gets its own data-plane namespace
per Environment, and the NetworkPolicy of each component only admits traffic
from inside that namespace (plus the gateway and system components).

## Namespace per project and environment

The ProjectReleaseBinding (`platform/projects/other.yaml`) creates the
namespace. Name format: `dp-<control-plane-ns>-<project>-<env>-<8 hex>`, for
example `dp-default-other-development-d378a01d` (observed manually on
2026-12-12). The hash is not stable across clusters, so find it by label:

```
kubectl get ns -l openchoreo.dev/project=other,openchoreo.dev/environment=development -o name
```

Order matters: apply the Project and its binding, wait for the binding to be
Ready, only then apply Components of that project. A Component applied before
the namespace exists can stay in `ResourceApplyFailed`. An unpinned
`other-development` binding (no `projectRelease`) went Ready on a new project;
the test waits for it up to 120 s.

## The NetworkPolicy

Each component with endpoints gets `openchoreo-<component>`
(`policyTypes: [Ingress]`). For `other-svc` with `visibility: [project]` the
ingress is (read from the cluster on 2026-12-12 with
`kubectl get networkpolicy openchoreo-other-svc -n <ns> -o json | jq .spec.ingress`):

```yaml
ingress:
- from:
  - podSelector: {}   # any pod in the same namespace
  ports:
  - port: 9090
    protocol: TCP
```

`podSelector: {}` without a namespaceSelector only matches the policy's own
namespace, so a pod in another project is not admitted. Components exposed
`external` add a rule for the gateway (see `docs/learn/gateway.md`).

## What is and is not isolated

- Isolated: ingress to component pods. Another project cannot call them.
- Not isolated: egress. The policy lists only `Ingress`, so pods can still
  initiate connections anywhere; isolation comes from the receiving side.
  The test does not exercise egress.
- Only components that have endpoints get a policy.

## Matrix (proved by `tests/acceptance/13-cell-isolation.sh`)

curl from a probe pod (`curlimages/curl`) to `http://<svc>.<ns>:9090/greeter/greet`,
5 s timeout. `000` means no answer (timeout).

| from \ to | `hello` (project default) | `other-svc` (project other) |
|-----------|---------------------------|-----------------------------|
| pod in `default` cell | 200 | 000 |
| pod in `other` cell   | 000 | 200 |

## Probe pod gotcha

A fresh `kubectl run --rm` curl pod gets "connection refused" for its first
seconds even inside its own namespace, because k3s kube-router has not yet
added the pod IP to its policy ipsets. The test starts a long-lived pod
(`sleep 300`), waits Ready, sleeps 20 s, then uses `kubectl exec`. It deletes
the pods in an EXIT trap (with `--now`, so none is left Terminating for test
00). Project `other` and `other-svc` are left running on purpose.
