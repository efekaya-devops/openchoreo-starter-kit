# Project bindings for every environment, automatically

## The problem

A Project only gets a data-plane namespace (its cell) in an environment once a
ProjectReleaseBinding for that environment exists. Nothing creates it: the
OpenChoreo controller fills `spec.projectRelease` on a binding that already
exists, it does not create the binding (measured 2026-12-14: `other-development`
was applied by hand without `projectRelease`, the live object had
`other-6d675ddbf6`, set by manager `manager`). `platform/projects/other.yaml` and
`scripts/new-namespace.sh` create only `development`. Result seen on 2026-12-14:
Resource `test-postgres-db` in project `other` failed on production with
`namespaces "dp-default-other-production-ce7a5e0b" not found`. Production runs on
`ClusterDataPlane/prod` (see [multi-cluster.md](multi-cluster.md)), so a
namespace made by hand on the main cluster cannot help.

## The rule

For every namespace labelled `openchoreo.dev/control-plane=true`, for every
Project in it:

- The wanted environments are every environment named in the Project's
  DeploymentPipeline `promotionPaths` (sources and targets) that exists as an
  Environment in that namespace. In `default` that is development, staging and
  production; in a namespace from `new-namespace.sh` it is the one environment.
- A missing binding is created as `<project>-<environment>` with
  `spec.owner.projectName`, `spec.environment` and the Pod Security
  `environmentConfigs.namespaceLabels` of `platform/base/project-default.yaml`.
  `projectRelease` is left out; the controller fills it.
- "Has a binding" means a binding with that `spec.owner.projectName` and
  `spec.environment`, whatever its name or labels. An existing binding is never
  modified.
- A binding whose `spec.owner.projectName` has no Project is deleted.
- Projects that are being deleted get no new bindings.

A binding you delete by hand while its Project exists comes back within about a
minute. To keep an environment away from a project, take it out of the
pipeline.

## The reconciler

`platform/base/project-binding-reconciler.yaml`: a CronJob every minute
(`concurrencyPolicy: Forbid`) in `openchoreo-control-plane`, applied by
`make platform` with the rest of `platform/base/`. One bash script (kubectl and
jq) in a ConfigMap, image `alpine/k8s:1.36.7` pinned by digest (tag built
2026-11-29, kubectl matches the cluster's 1.36). Pod: non-root (uid 65534),
read-only root filesystem, all capabilities dropped, seccomp `RuntimeDefault`,
`/tmp` is an emptyDir. The ClusterRole allows only: list namespaces; get and
list projects, deploymentpipelines, environments; get, list, create and delete
projectreleasebindings. It prints one line per change:

```
created default/pbdemo-staging
deleted default/pbghost-development (project pbghost is gone)
```

The Argo CD copy of `platform/base` (Gitea, [gitops-argocd.md](gitops-argocd.md))
is seeded only into an empty repo, so an existing install gets the file by
`make platform` or by committing it to Gitea. Not tested: a re-seeded Gitea.

## What the controller already does

Deleting a Project removes its bindings: the Project has the finalizer
`openchoreo.dev/project-cleanup`, and the controller logs `Deleting
ProjectReleaseBindings` (measured, controller-manager log). The reconciler's delete
only catches orphans that survive a Project delete, for instance a binding
applied for a project that never existed.

Deleting a binding removes its data-plane namespace, on both clusters (measured
2026-12-14: `kubectl delete projectreleasebinding pbdemo-staging
pbdemo-production --wait=true`; right after it returned the staging namespace on
the main cluster and the production namespace on the prod cluster were gone). The
namespace name is derived with a hash, so the same name comes back when the
binding does.

## Measured delay

The CronJob ticks every minute, so create and orphan delete take up to 60 s plus
the controller's own work.

| What | Measured (2026-12-14) |
|---|---|
| Project applied, three bindings Ready | 15 s (tick fell right after), 67 s, 13 s (test 62) |
| Production namespace on the prod cluster | exists when the binding is Ready |
| Project deleted, bindings gone | `kubectl delete project --wait` returned after about 37 s with the bindings already gone |
| Orphan binding deleted | 9 s, 23 s, 13 s |
| Binding in `new-namespace.sh` namespace | Ready within the 150 s limit of test 62 |

Test `tests/acceptance/62-project-bindings.sh` asserts all of it with a limit of
150 s. In a namespace from `new-namespace.sh` a controller-filled
`projectRelease` is shown by the binding becoming Ready: without it the binding
says `spec.projectRelease is unset; pin a ProjectRelease to deploy this binding`
(measured on a binding for a project that does not exist).

Not tested: more than two projects at once, a pipeline with an environment from
another namespace, a controller restart in the middle of a delete.
