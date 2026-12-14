# Multi-cluster promotion: production on the second data plane

Environment `production` now runs on the second data plane `prod` (k3d
cluster `openchoreo-prod`, see `docs/learn/multi-cluster.md`). This page
records what moving it took, why, and how to verify it.

## Why the Environment had to be re-created

`spec.dataPlaneRef` is immutable once set (CEL rule
`dataPlaneRef is immutable once set`), so an existing Environment cannot
be edited to point at another ClusterDataPlane. The move is a
delete-and-recreate, done by `scripts/move-production-env.sh` (idempotent;
prints `ok: already on prod` when there is nothing to do).

Deleting the Environment also deletes each project's ProjectReleaseBinding for
production (`default-production`; the install made it, the repo does not have
it). Without it no namespace exists on the prod plane and every production
ReleaseBinding fails with `namespaces "dp-default-default-production-..." not found`.
The script records those projects first and re-creates their bindings at the
end (step e). Measured 2026-12-12: re-applying `default-production` by hand
created `dp-default-default-production-86697425` on the prod cluster; a
ReleaseBinding that had already failed recovered only after a change to it
(an annotation was enough).

## What blocks the deletion, and the order that works

Three objects form a deletion chain, each guarded by a finalizer:

1. **ReleaseBindings** for production (`hello-production`,
   `dbdemo-production`) carry `openchoreo.dev/releasebinding-cleanup` and
   must go first, since they render the workloads that the plane owns.
2. **DeploymentPipeline `default`** lists `production` in its
   promotionPaths; the controller answers the Environment's deletion with
   `DeletionBlocked: environment is referenced by DeploymentPipeline
   "default"`. The pipeline itself cannot be deleted while Projects
   reference it (`DeletionBlocked: ... referenced by 2 project(s)`).
   Break the chain: create a throwaway pipeline (`tmp-pipeline`, empty
   `promotionPaths`), repoint the Projects (`spec.deploymentPipelineRef`
   is mutable), delete the real pipeline, wait for it to be gone.
3. **Environment `production`** then deletes cleanly; its finalizer
   `openchoreo.dev/environment-cleanup` removes the rendered resources
   from the old plane.

After that: `kubectl apply --server-side --force-conflicts
--field-manager=app-platform -f platform/base/` re-creates the pipeline
and the three Environments (production now on `prod`), and the script
restores the Project refs and deletes the throwaway pipeline. Never patch
a finalizer away; if a deletion hangs, the reason is in
`.status.conditions[].message`.

The `ResourceReleaseBinding dbdemo-postgres-production` (retainPolicy
Retain) was left untouched: it is a control-plane object and survives the
move; its rendered Postgres appears on the prod plane by itself once a
production consumer binding exists.

## Where a binding runs: the two queries

Rendered namespaces are labelled, so the cluster an environment runs on is
always answerable by label query. Never hard-code the `dp-...` namespace:

```sh
# production hello Deployments on the FIRST cluster (expect: empty)
kubectl get deploy -A -l openchoreo.dev/component=hello,openchoreo.dev/environment=production

# ...and on the PROD cluster (expect: one, readyReplicas >= 1)
kubectl --kubeconfig "$HOME/.kube/k3d-openchoreo-prod.yaml" \
  get deploy -A -l openchoreo.dev/component=hello,openchoreo.dev/environment=production
```

The same two queries with `openchoreo.dev/environment=development` return
the development workload on the first cluster only.

## Reaching production: port 19081

The prod cluster's gateway listens on 19080 in-cluster and is mapped to
host port **19081** (`platform/multicluster/config-prod.yaml` k3d
loadbalancer mapping). Route hostnames (`production-default.openchoreoapis.localhost`)
resolve to 127.0.0.1 via `*.localhost`, so from the host:

```sh
curl "http://production-default.openchoreoapis.localhost:19081<hello-http-path>/greeter/greet"
```

must answer HTTP 200, which `tests/acceptance/26-multi-cluster-promotion.sh`
proves end to end.

## Fresh-install order

```sh
make up        # first cluster openchoreo
make up-prod   # second cluster openchoreo-prod (needs enough VM memory)
make platform  # server-side apply of platform/base/ — production lands on prod
```

On an install that already ran `make platform` with production on
`default`, run `scripts/move-production-env.sh` instead of re-applying:
a plain re-apply hits the immutable `dataPlaneRef` rule.