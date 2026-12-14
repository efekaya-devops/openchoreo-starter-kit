# Install: how `make up` bootstraps all planes

- Upstream ships one script, `install/k3d/k3d-install.sh`. Vendored at `scripts/install/install.sh` with one local change (listed in `scripts/install/PATCHES.md`), pinned to OpenRiti (OpenChoreo) v1.3.4, Apache-2.0.
- It creates the k3d cluster, then installs cert-manager, External Secrets, kgateway, OpenBao, Thunder, and the control and data planes. `--with-build` adds the workflow plane; `--with-observability` adds the observability plane.
- Outside a checkout it runs in "remote" mode and needs `--version`; it fetches values files from raw.githubusercontent.com at tag `v<version>`. `make up` passes `--version` from the profile.
- It uses `kubectl --context k3d-<name>`; the kubeconfig comes from the `KUBECONFIG` env var, which the Makefile sets to `~/.kube/k3d-openchoreo.yaml`.
- Idempotence: the script uses `helm upgrade --install`, but cluster creation is not guarded, so `make up` skips the whole install when `k3d cluster list $CLUSTER_NAME` exits 0.
- Test: `tests/acceptance/01-up-idempotent.sh` runs `make up` twice and expects exit 0 both times.

## Profiles

Install options live in `profiles/<name>.env`, not in the Makefile or the script. `make up` reads `profiles/$(PROFILE).env` (default `local`):

- `OPENCHOREO_VERSION`, `CLUSTER_NAME`: passed as `--version` and `--cluster-name`.
- `WITH_BUILD`, `WITH_OBSERVABILITY`: `true` adds `--with-build` / `--with-observability`.
- `OPENSEARCH_CPU_REQUEST`: exported to `install.sh` (the one local patch).

A second install copies `profiles/example-small.env` and runs `make up PROFILE=<name>`. A missing profile stops make with the list of available ones. Other targets (`make down`, acceptance tests, `up-prod`) still assume the cluster `openchoreo`. Test `41-install-profile.sh` checks this with `make -n` only.
