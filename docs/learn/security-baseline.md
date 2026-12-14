# Security baseline for golden paths

The four golden-path ComponentTypes in `platform/golden-paths/` (`http-service`,
`worker`, `web-frontend`, `cronjob`) render hardened pods without the developer
doing anything. Proven by `tests/acceptance/39-golden-security.sh`, which deploys
`gp-http` and `gp-cron`, asserts every field on the rendered Deployment and
CronJob, and checks that the hardened pod runs and answers.

## The settings

Pod level:

| Setting | Why |
|---|---|
| `runAsNonRoot: true` | Kubelet refuses an image whose user is root, so a compromised app is not uid 0. |
| `seccompProfile: {type: RuntimeDefault}` | Blocks the syscalls a container runtime blocks by default; k8s itself leaves seccomp off unless asked. |
| `automountServiceAccountToken: false` | An app that never calls the Kubernetes API gets no API token to steal. |

Container level:

| Setting | Why |
|---|---|
| `allowPrivilegeEscalation: false` | No setuid or file-capability tricks to gain more than the process started with. |
| `readOnlyRootFilesystem: true` | An attacker cannot drop binaries or edit the image's files. |
| `capabilities: {drop: [ALL]}` | The Linux capabilities containers get by default (chown, net_raw, ...) are not needed by an app. |

Writable scratch space: an `emptyDir` volume `tmp` mounted at `/tmp`. Most apps
write there, and it keeps the read-only root workable. The expressions append it
to the existing lists (`configurations.toVolumes() + dependencies.toVolumes() + [...]`),
so configuration and dependency volumes are kept.

An app that needs another writable path (a cache dir, nginx's `/var/cache`)
has to be fixed at the image or with a further emptyDir in the ComponentType.

## What is NOT hardened

The upstream ClusterComponentTypes (`service`, `web-application`, `worker`,
`scheduled-task`) contain no `securityContext` at all (measured 2026-12-12):
pods run as the image's user, with the default capability set, a writable root
and a mounted service-account token. A Component that picks `deployment/service`
instead of `deployment/http-service` gets none of the above.

## Steering developers to the golden paths

- Keep the golden paths the documented default (samples, docs, Backstage
  template) and name the upstream types as "unhardened".
- Restrict who can pick the upstream types: the Component's `componentType`
  field is the control point, so an authz role that lets developers create
  Components only with `deployment/http-service`, `deployment/worker`,
  `deployment/web-frontend` and `cronjob/cronjob` removes the choice. Not done
  here, see docs/learn/agent-authz.md for how roles are written.
- Pod Security Admission on the app namespaces is the backstop for pods that do
  not come from a golden path, see below.

## Live findings

- `ghcr.io/openchoreo/samples/greeter-service` (uid 10014) runs with a read-only
  root and all capabilities dropped; no extra mount was needed beyond `/tmp`.
- The `golden-cronjob` sample used `busybox:1.36`, whose default user is root;
  with `runAsNonRoot: true` the kubelet refuses such a container. The sample
  now uses the greeter image (uid 10014), and test 39 starts one Job from the
  CronJob and waits for it to complete. A cronjob image must set a numeric
  non-root `USER`.
- CEL typing: `toVolumes()` returns typed entries, so a plain `[{...}]` literal
  is rejected on apply (`no matching overload for '_+_'`); the literal is
  wrapped in `dyn(...)`. The expression is also single-quoted in YAML, because
  the `": "` inside it breaks a plain scalar.
- Re-applying a ComponentType re-renders existing Components of that type, so
  all running golden-path Components pick the baseline up on the next apply.

## Pod Security Admission on app namespaces

Kubernetes (and k3s, where the plugin is on by default) checks every pod against
a Pod Security level set by namespace labels:

| Label | Value | Effect |
|---|---|---|
| `pod-security.kubernetes.io/enforce` | `baseline` | Pods that break baseline (privileged, hostPath, hostNetwork, added capabilities, ...) are refused. |
| `pod-security.kubernetes.io/warn` | `restricted` | The client sees a warning for pods that would break `restricted`. |
| `pod-security.kubernetes.io/audit` | `restricted` | Same, as an audit-log annotation. |

Where the labels come from: every data-plane namespace is rendered from the
`cell-namespace` resource of the ClusterProjectType `default`, whose labels are
`oc_merge(metadata.labels, environmentConfigs.namespaceLabels)`. The platform
sets `spec.environmentConfigs.namespaceLabels` on each ProjectReleaseBinding, so
the upstream type is not patched. The bindings are in `platform/base/project-default.yaml`
(`default-development|staging|production`), `platform/projects/other.yaml`,
and the heredocs in `scripts/new-namespace.sh` and `scripts/move-production-env.sh`.
A binding without `environmentConfigs` renders a namespace without the labels,
so every new binding must carry them. Test 40 asserts the labels in the
`default` and `other` development namespaces and the production namespace on the
`prod` cluster, and that a privileged pod is refused with `violates PodSecurity`.

Why `restricted` is warn-only: the upstream ClusterComponentTypes are not
hardened, so their pods fail `restricted` (measured: allowPrivilegeEscalation,
capabilities, runAsNonRoot, seccompProfile). Enforcing it would break them.
Once every Component uses a golden path, `enforce` can move to `restricted`.

Existing workloads: a server dry-run create of every running pod in the three
default/other namespaces (including both Postgres pods) was admitted by
`baseline`; only the `restricted` warning appeared. Changing labels does not
evict running pods, it only affects new ones.
