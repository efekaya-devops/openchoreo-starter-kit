# Teardown: `make down` / `make verify-down`

- `make down` runs `scripts/check-down.sh`, which deletes the k3d cluster `openchoreo` and removes the kubeconfig `~/.kube/k3d-openchoreo.yaml`.
- `scripts/check-down.sh` is guarded and idempotent: it deletes only if `k3d cluster list openchoreo` exits 0, then asserts the cluster is gone from `k3d cluster list --no-headers` and the kubeconfig file no longer exists. Exit 0 on success, non-zero on failure.
- `make verify-down` runs the same script as an explicit destructive check target. It is destructive: **never** add `verify-down` (or `down`) to `make acceptance`, which must stay non-destructive and must not delete the running cluster.
- After a teardown, restore the environment with `make up` (skips install only while the cluster exists; after `down` it reinstalls all planes, v1.3.4).
- `k3d cluster delete` removes the cluster but not the kubeconfig file the Makefile points `KUBECONFIG` at, so the script removes it explicitly.
- The script also deletes the optional second cluster `openchoreo-prod` and `~/.kube/k3d-openchoreo-prod.yaml` when they exist (see `docs/learn/multi-cluster.md`). Without a prod cluster that part is a silent no-op.
