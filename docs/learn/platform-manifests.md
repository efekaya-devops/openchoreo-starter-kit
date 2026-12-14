# Platform manifests

## What was exported

OpenRiti's installer creates four default objects, all in namespace `default`
with `apiVersion: openchoreo.dev/v1alpha1`:

- **Project** `default`: `spec.type: ClusterProjectType/default`,
  `spec.deploymentPipelineRef: DeploymentPipeline/default`.
- **Environment** × 3: `development`, `staging`, `production`. Each has
  `spec.dataPlaneRef: ClusterDataPlane/default` and `spec.gateway: {}`;
  only production sets `spec.isProduction: true`.
- **DeploymentPipeline** `default`: `spec.promotionPaths` set to
  development → staging, staging → production.

They live in `platform/base/`, one file per object type
(`project-default.yaml`, `environments.yaml`,
`deployment-pipeline-default.yaml`).

## How the export was cleaned

`kubectl get … -o yaml` output carries runtime noise. What was stripped:

- `status`, `uid`, `resourceVersion`, `generation`, `creationTimestamp`,
  `managedFields`.
- The `kubectl.kubernetes.io/last-applied-configuration` annotation (only
  present because the installer used client-side apply).

What was kept: `spec`, the label `openchoreo.dev/name: <name>`, and the
annotations `openchoreo.dev/display-name` and `openchoreo.dev/description`.

One-liner that does the whole export (JSON in, clean YAML out):

```sh
kubectl get project,environment,deploymentpipeline -n default -o json \
  | jq '{apiVersion:"v1",kind:"List",items:[.items[] | {apiVersion,kind,
       metadata:{name:.metadata.name,namespace:.metadata.namespace,
       labels:.metadata.labels,
       annotations:(.metadata.annotations|del(.["kubectl.kubernetes.io/last-applied-configuration"]))},
       spec}]}' \
  | yq -P
```

## Applying: `make platform`

```sh
kubectl apply --server-side --force-conflicts --field-manager=app-platform -f platform/base/
```

- `--server-side` + `--force-conflicts` because the objects were originally
  created by the installer with a different field manager; without these,
  apply would fail with an ownership conflict.
- `--field-manager=app-platform` gives this repo a stable ownership name
  (reused by the drift test); a second run is a no-op, so `make up && make platform`
  is idempotent.

## Gotchas

- `kubectl explain <kind> .spec` confirms field names before writing YAML
  (e.g. `isProduction`, `promotionPaths`).
- `make check` dry-runs every manifest under `platform/` with client-side
  `kubectl apply --dry-run=server`; on these objects it prints a harmless
  "missing last-applied-configuration" warning because `make platform` uses
  server-side apply.
- The default Project is **namespaced** (namespace `default`), even though
  its `type` points at the cluster-scoped `ClusterProjectType`.