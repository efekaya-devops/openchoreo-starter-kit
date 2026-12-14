# Secrets: OpenBao value to pod env var

A value stored in OpenBao reaches a pod as an environment variable, with the
value never in git. Proven by `tests/acceptance/22-secrets.sh`.

## The path

1. The value lives in OpenBao, key `secret/demo-secret`, field `value`.
2. A `SecretReference` (`platform/samples/secrets/secretreference.yaml`) names
   it: `remoteRef: {key: demo-secret, property: value}`. The store's
   `path: secret` is the mount, so `key` has no `secret/` prefix.
3. The Workload env entry points at the reference
   (`platform/samples/secrets/secretdemo.yaml`):
   `env: [{key: DEMO_SECRET, valueFrom: {secretKeyRef: {name: demo-secret, key: token}}}]`.
   `name` is the SecretReference, `key` is one of its `data[].secretKey`.
4. When the ReleaseBinding renders, the platform creates one ExternalSecret per
   component and environment (`secretdemo-development-env-secrets-<hash>`,
   refresh 15 s, store `default`) and the pod gets it through `envFrom`. The
   env var name is the Workload `env[].key` (`DEMO_SECRET`), not the
   SecretReference `secretKey`.

The SecretReference controller does nothing itself and its `status` stays
empty; it is only read when the consumer's ReleaseBinding renders. Its
`template` and `refreshInterval` are not used by the `worker`/`service`
component types. Apply the SecretReference before the Workload: a missing
reference or a `secretKeyRef.key` that is not in `data` fails the render.

## How a team writes a value

```bash
kubectl exec -n openbao openbao-0 -- sh -c "BAO_TOKEN=root bao kv put secret/demo-secret value='<v>'"
```

`BAO_ADDR` is already set in the container; the output (version metadata) never
contains the value. The API alternative (standard KV v2 API; `secret/data/` is
the KV v2 data path):

```bash
kubectl port-forward -n openbao svc/openbao 8200:8200
curl -H 'X-Vault-Token: root' -d '{"data":{"value":"<v>"}}' http://127.0.0.1:8200/v1/secret/data/demo-secret
```

`root` is the dev install's token. There is no ingress to OpenBao.

## Pitfalls

- Whole JSON: without `remoteRef.property` the Vault provider returns the whole
  secret as JSON (`{"value":"..."}`), not the string. Always set `property: value`
  (every working ExternalSecret on this cluster does). Upstream's go-greeter
  sample omits it; do not copy that. (Provider behaviour, not observed here.)
- Missing key: an ExternalSecret reading a key that is not in OpenBao ends
  `Ready=False`, reason `SecretSyncedError`, "could not get secret data from
  provider". The pod then never gets its Secret and sits in
  `CreateContainerConfigError`. Write the value first, then apply.
- Dev-mode store: OpenBao here runs `bao server -dev`, in memory. Everything
  written is lost when `openbao-0` or the cluster restarts; only the install-time
  seeds come back.
- Rotation: a changed value reaches the Secret within about 15 s, but a running
  pod keeps the env it started with. Restart the pod. Measured: a pod recreated
  right after `bao kv put`, before the 15 s refresh, started with the previous
  value, so the test waits for the Secret to carry the new value before it
  deletes the pod.
