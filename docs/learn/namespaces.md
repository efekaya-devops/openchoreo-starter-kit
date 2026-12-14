# Team namespaces for any name

An OpenChoreo namespace is a Kubernetes namespace labelled
`openchoreo.dev/control-plane=true` (`default` has exactly that label). Proven
by `tests/acceptance/36-new-namespace.sh`.

## What a namespace needs

Environments, DeploymentPipelines, Projects, Components and Workloads are
namespaced, so a new namespace needs its own copies:

1. the labelled Kubernetes Namespace
2. an Environment (same `spec.dataPlaneRef` as in `default`, so it lands on the
   same data plane)
3. a DeploymentPipeline `default` naming that environment
4. a Project (`deploymentPipelineRef` plus `type: ClusterProjectType/default`)
5. a ProjectReleaseBinding `<project>-<env>`, which creates the data-plane
   namespace

The set goes Ready in about 15 s. Apply Components only after the binding is
Ready: a Component applied before its namespace objects exist fails with
`namespaces ... not found` and does not recover.

## The data-plane namespace name

Generated, not chosen: `dp-<namespace>-<project>-<env>-<hash>`, read from the
binding's `.status.namespace`. The live system cuts the namespace segment to
its first 13 characters (`abcdefghijklmnopqrst` gives
`dp-abcdefghijklm-default-development-...`); the hash keeps two long names that
share a prefix apart.

The console lists every labelled namespace as a Domain, with no extra step.
A workload that moves gets a new external host (`development-<namespace>`) and
a new in-cluster host
(`<component>.dp-<namespace>-<project>-<env>-<hash>.svc.cluster.local`); the
path stays.

## Usage

```bash
scripts/new-namespace.sh team-a                    # create, idempotent
scripts/new-namespace.sh team-a --env development --project default
scripts/new-namespace.sh team-a --delete           # remove
```

`<name>` must be a DNS label of at most 40 characters. `default` is never
touched. `--delete` refuses a namespace without the control-plane label or with
Components in it (delete those first, with `--wait=true`). Otherwise it deletes
bindings, projects, pipelines and environments, waits for the data-plane
namespaces to disappear, then deletes the namespace.

A Project in any namespace gets a binding for every environment of its pipeline
without extra steps: [project-bindings.md](project-bindings.md).
