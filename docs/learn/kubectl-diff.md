# kubectl diff

## What it does

`kubectl diff` runs the manifest through a server-side dry-run apply and
compares the result with the live object. It changes nothing. Used as the
canonical GitOps gate: repo matches cluster → exit 0; anything else → non-zero.

## The gate in tests/acceptance/10-drift.sh

```sh
kubectl diff --server-side --force-conflicts \
  --field-manager=app-platform -f platform/base/
```

- Exit codes: **0 = no drift, 1 = drift, >1 = error**. The test treats any
  non-zero as failure, never an error as "no drift".
- `--server-side --force-conflicts --field-manager=app-platform` mirror
  `make platform`. Without `--force-conflicts`, a field another manager owns
  gives `Error from server (Conflict)` and exit 2 instead of a diff.
- Scope is `platform/base/` only, not all of `platform/`: samples
  (`platform/samples/`) change by themselves (status, releases) and would
  make the gate flaky.
- A warning `Object ... keeps changing, diffing without lock` is harmless:
  controllers keep updating status while we diff.

## What counts as drift (measured on k3d, 2026-12-11)

Server-side diff only compares fields the **manifest sets**:

- Changing a value the manifest owns → **drift**. Measured:
  `kubectl annotate environment staging -n default --overwrite
  openchoreo.dev/display-name=Drifted` → diff, exit 1.
- Adding a **new live label** the manifest does not set → **no drift**, exit 0.
- Adding a **new live spec field** the manifest does not set
  (`isProduction` on staging) → **no drift**, exit 0.

So the gate proves "the repo's declared state is what's live", not "nothing
in the cluster changed". That is the GitOps property: a controller or
a human may add things; if the repo disagrees with itself about what it
declares, the gate fails.

## Restoring after a proof

`make platform` (server-side apply with `--force-conflicts`, field manager
`app-platform`) puts the drifted value back. Verified: display-name returns
to `Staging` and the diff returns 0.