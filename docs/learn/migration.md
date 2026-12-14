# Migrate a workload to another namespace

`scripts/migrate-workload.sh <component> <from-ns> <to-ns> [--env development] [--cutover [--force]]`
moves a stateless workload to another OpenChoreo namespace on the same
environment. Proven by `tests/acceptance/37-migrate-workload.sh` (move) and
`tests/acceptance/38-migrate-with-secret.sh` (secret carried, dependant blocks
cutover), with the samples in `platform/samples/migration/`.

## When to use it

- A team gets its own namespace (`scripts/new-namespace.sh`, see
  [namespaces.md](namespaces.md)) and its services should live there.
- The workload is stateless. Data in a Postgres Resource or a PVC does not move.
- Only the `development` environment (or whichever `--env` names) is moved;
  other environments are left alone.

## Steps

1. Preflight, all before anything changes: `<to-ns>` carries
   `openchoreo.dev/control-plane=true`; its Environment is Ready; the
   component's Project exists there with a Ready ProjectReleaseBinding; no
   component of that name exists there; every SecretReference the Workload names
   exists in `<from-ns>`. Any failure exits 1.
2. Copy each SecretReference the Workload names (`spec.container.env[]` and
   `files[]` `valueFrom.secretKeyRef.name`) that `<to-ns>` does not already have,
   then the Component, then the Workload, into `<to-ns>`. A SecretReference that
   already exists there is skipped, not compared. The copies of the SecretReferences
   are removed again if verify fails. The source SecretReference stays after
   `--cutover` (other workloads may use it).
   For the Component and Workload, only `apiVersion`,
   `kind`, `metadata.name/labels/annotations` (minus `last-applied-configuration`)
   and `spec` are kept; `kubectl apply` needed nothing more.
3. Verify: the ReleaseBinding in `<to-ns>` is Ready (180 s) and every external
   endpoint answers (60 s). A 404 only counts when the app produced it: the
   gateway adds `x-envoy-upstream-service-time`, a missing route does not.
4. Print old and new hosts per endpoint.
5. `--cutover` removes the source, unless a Workload in `<from-ns>` lists the
   component under `spec.dependencies.endpoints[].component`. Then the script
   prints those callers and exits 1 before anything is copied; `--force`
   goes ahead anyway. Without `--cutover` it only warns. Without it both copies keep running, so
   callers can switch first and you cut over later.

If the source component has bindings for other environments, only the
`<env>` ReleaseBinding is deleted. The script then waits 30 s; if the binding
is back it sets the source `spec.autoDeploy=false` and deletes it again.
Measured by hand on 2026-12-12, not by a test: deleting `migdemo-development`
of an `autoDeploy: true` component, it was back within 6 s (checked every 6 s
for 42 s); after patching `spec.autoDeploy=false` the delete held for 30 s.
The script's own multi-environment branch has not run live; test 37 only
covers the single-environment cutover.

## What changes for callers

The path stays (`/<component>-<endpoint>/...`). The hosts change:

| | before | after |
|---|---|---|
| gateway | `development-<from-ns>.openchoreoapis.localhost:19080` | `development-<to-ns>.openchoreoapis.localhost:19080` |
| in cluster | `<component>.dp-<from-ns>-<project>-<env>-<hash>.svc.cluster.local` | `<component>.dp-<to-ns>-<project>-<env>-<hash>.svc.cluster.local` |

The namespace segment of the data-plane namespace is cut to 13 characters
(test 36 asserts `^dp-${ns:0:13}-`; test 37 ran in
`dp-migdemo-targe-default-development-3919a4be`). Hardcoded hosts must be
changed. Because the old copy keeps running until `--cutover`,
there is no downtime for anyone who switches to the new address first.

## Secrets

`migdemo` reads `MIGDEMO_TOKEN` from SecretReference `migdemo-secret`
(`platform/samples/migration/`, OpenBao key `secret/migdemo-secret`, field `value`).
The SecretReference only names the OpenBao key, the value stays in OpenBao, so
copying the SecretReference to `<to-ns>` is enough. (Test 37 also writes the key and applies the SecretReference now, because
`migdemo.yaml` needs both.) Test 38 writes a random value, migrates, and reads `printenv MIGDEMO_TOKEN` in the migrated pod:
measured (test 38, 2026-12-12): `ok: MIGDEMO_TOKEN = tok-1797089825-6196 inside
migdemo-development-3de5300d-64ccf99bc8-p9gxc`, byte for byte the value written.
Test 38 force-syncs the ExternalSecret
(`kubectl annotate externalsecret ... force-sync=$(date +%s) --overwrite`) if the
pod has no value after 30 s; whether that fired in the run above was not recorded.
The script stops in preflight if the SecretReference is missing in `<from-ns>`
(script code, not tested). The OpenBao key is not copied or checked; a pod
started before the key exists lacks its Secret (documented in test 22 and
[secrets.md](secrets.md), not re-tested here).

## Dependants and namespaces

`kubectl explain workload.spec.dependencies.endpoints` on this cluster
(`kubectl` v1.35.0, server v1.36.1+k3s1, 2026-12-12) lists these fields:

```
component   <string> -required-
envBindings <Object> -required-
name        <string> -required-
project     <string>
visibility  <string> -required-   enum: project, namespace
```

There is no `namespace` field (measured, the output above). The `project`
description still says "Required when namespace is specified"; no such field
exists. Measured: a Workload whose
dependency carries `namespace: other` is rejected by
`kubectl apply --dry-run=server` with `strict decoding error: unknown field
"spec.dependencies.endpoints[0].namespace"`. So a dependency
cannot name another namespace. Resolution across namespaces was not tested;
`visibility: namespace` is read here as "other projects of the same namespace"
(from the enum, not tested).

What follows when a component moves:

- A caller left behind in `<from-ns>` loses its target (measured, last bullet). Move callers and callee
  together, or switch the caller to the external URL (`development-<to-ns>...`) or the new
  in-cluster host, which are hardcoded values you maintain yourself.
- The script finds callers by `.spec.dependencies.endpoints[].component` in
  `<from-ns>`. It cannot see callers that use a hardcoded URL; those are on you.
- `--cutover --force` goes through anyway. Measured (test 38 prints it 20 s
  after the forced cutover): `migdemo-caller-development Ready=False/ConnectionsPending:
  1 connections pending, 0 resolved`. What the caller's running pod does was not checked.

## Rollback

Verify failed: the script deletes the copy in `<to-ns>` and exits 1. The source
was never touched. After `--cutover` there is no undo; migrate back with the
arguments swapped (`<to-ns>` as source) while the manifests still exist.

## Measured

`migdemo` from `default` to `migdemo-target` with `--cutover` (copy, Ready,
gateway answers, source deleted and pods gone), printed by test 37 as
`migration took Ns`: 19 s standalone, 27 s and 29 s inside full suite runs.
The multi-environment branch adds its 30 s wait (script behaviour, not
measured).
