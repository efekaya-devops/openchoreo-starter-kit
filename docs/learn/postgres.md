# Managed Postgres

A team asks for a database by name and gets the connection details as
environment variables in its component. No Secret is copied by hand.

## The three objects

1. **Resource** `dbdemo-postgres` (`platform/samples/postgres/resource.yaml`):
   project `default`, type `ClusterResourceType/postgres`, parameter
   `database: appdb`. This only says "I want this database"; nothing runs yet.
2. **ResourceReleaseBinding** `dbdemo-postgres-development`: puts the database
   in one environment. The Resource controller cuts a **ResourceRelease**
   itself and writes its name to `.status.latestRelease.name`; the binding
   must pin it in `spec.resourceRelease`. The controller never creates or
   edits bindings, so without the pin the binding stays pending. The sample
   has `__RESOURCE_RELEASE__` in the `.tmpl` file; the test replaces it with
   `sed` and applies it. Re-pinning each run keeps it on the newest release.
3. **Component** `dbdemo` (`deployment/worker`) with a **Workload** that lists
   the Resource in `dependencies.resources`.

## The five env vars

```yaml
dependencies:
  resources:
    - ref: dbdemo-postgres
      envBindings:
        host: DB_HOST
        port: DB_PORT
        username: DB_USER
        password: DB_PASSWORD
        database: DB_NAME
```

Keys are output names of the type (`host`, `port`, `database`, `username`,
`password`, `url`, `adminURL`, `adminPassword`); an unknown key leaves the
consumer pending. `host` and `port` are plain values, `username` and
`database` come from a ConfigMap, and `password` is a `secretKeyRef` into
Secret `<name>-creds`, so the password never passes through the control plane.
The `dbdemo-development` ReleaseBinding waits (`ResourceDependenciesReady`)
until the database binding of the same project and environment is Ready.

Why not add this to `hello`: tests 05/06 promote hello to staging and
production, which have no database binding, and the promoted binding would
block. That is why the consumer is a separate component.

## Proof

`tests/acceptance/20-postgres.sh` waits for both bindings, asserts the five
variables in the consumer pod and runs `SELECT 1` from that pod with only
those variables (`psql` is in `postgres:16-alpine`, the same image the
database uses). The password is never printed.

## retainPolicy

`spec.retainPolicy` on the ResourceReleaseBinding is `Delete` or `Retain`
(unset falls back to the type's default, which is `Delete`). With `Delete`,
deleting the binding removes the data-plane objects. `Retain` is covered with
staging and production (test 21).

## Storage is ephemeral

Per binding, `resourceTypeEnvironmentConfigs.persistenceEnabled` defaults to
`false`: the data volume is an `emptyDir` and the data is gone when the pod is
recreated. Fine for development. Staging and production set it to `true`.
`memory` defaults to 256Mi.

## Measured notes

- Binding conditions: `Synced`, `OutputsResolved`, `ResourcesReady`, `Ready`.
- The init scripts of the type always create a second superuser `demo` with a
  fixed password, whatever `adminEnabled` says. The Service is cluster-internal
  only, but treat these databases as demo-grade.

# Staging and production

One Resource, one ResourceReleaseBinding per environment, each with its own
settings. `dbdemo-postgres-staging` and `dbdemo-postgres-production` pin the
same ResourceRelease as development, set
`resourceTypeEnvironmentConfigs: {persistenceEnabled: true}`, and differ in
`retainPolicy`. Then `dbdemo-staging` / `dbdemo-production` (ReleaseBindings
with `releaseName` copied from `dbdemo-development`, as in
[promote-to-staging](promote-to-staging.md)) promote the consumer. Order
matters: the consumer binding stays pending until the database binding of the
same environment is Ready, so apply the database bindings first.
`tests/acceptance/21-postgres-environments.sh` does this.

| Environment | retainPolicy | Storage |
|---|---|---|
| development | Delete | emptyDir |
| staging | Delete | PVC `data-r-dbdemo-postgres-staging-<hash>-0` |
| production | Retain | PVC `data-r-dbdemo-postgres-production-<hash>-0` |

## Why persistenceEnabled

Default is an `emptyDir`: the data is gone when the pod is recreated. With
`persistenceEnabled: true` the StatefulSet gets a `volumeClaimTemplates` entry
`data` (default StorageClass, `storageSize` 1Gi) and `PGDATA` in a
subdirectory. The test writes a table in production, deletes the Postgres pod
and reads the table back. The StorageClass here is `local-path`
(WaitForFirstConsumer), so the PVC is Pending until the pod schedules.
Never set `adminEnabled` in these environments (Adminer with a `demo`
superuser on the gateway).

## What Retain does

Deleting a binding with `retainPolicy: Delete` removes its RenderedRelease and
all data-plane objects, including the PVC (the StatefulSet has
`persistentVolumeClaimRetentionPolicy.whenDeleted: Delete`). With `Retain` the
controller keeps the RenderedRelease and every data-plane object, sets
condition `Finalizing` (reason `RetainHold`) and the binding stays
`Terminating` until a platform engineer clears the finalizer by hand. The test
never deletes the production binding or the Resource, for that reason. This
behaviour is read from the upstream controller, not run here.

Manual cleanup of a retained database:

1. Back up or export the data if it is still needed.
2. Delete the data-plane objects in the environment namespace (StatefulSet,
   PVC, Service, ConfigMaps, ExternalSecrets) or keep them on purpose.
3. Remove only the cleanup finalizer (other finalizers stay):
   `i=$(kubectl get resourcereleasebinding dbdemo-postgres-production -n default -o json | jq '.metadata.finalizers | index("openchoreo.dev/resourcereleasebinding-cleanup")')`
   then `kubectl patch resourcereleasebinding dbdemo-postgres-production -n default --type=json -p "[{\"op\":\"remove\",\"path\":\"/metadata/finalizers/$i\"}]"`.
