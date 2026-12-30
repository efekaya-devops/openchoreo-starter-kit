# Changelog

## v0.1.0 (2026-12-30)

Pinned to OpenChoreo (OpenRiti) 1.3.5, released 2026-12-14. Its release notes list two controller and API fixes (RenderedRelease cleanup, release snapshot validation); the k3d install script is identical to 1.3.4, so the vendored script and its patches did not change.

### Added

- Local install in two k3d clusters with `make up` and `make up-prod`, and an acceptance suite (`make acceptance`) that checks the result.
- First look: `make preflight` and `make demo` install a light profile (no build or observability plane), apply the platform base and deploy the sample service.
- Live cluster mode: `make cluster-up`, `cluster-platform`, `cluster-smoke` and `cluster-down` install on any Kubernetes 1.34+ cluster with a LoadBalancer. Build and observability are add-ons. Tested with OpenChoreo 1.3.4 on AKS (Cilium, 2 nodes, 32 of 32 smoke tests) and on k3d with MetalLB (29 of 29 without observability); not repeated with 1.3.5.
- Install profiles in `profiles/*.env` (version, cluster name, add-ons, OpenSearch CPU request).
- `STARTER_KIT_DENY_CONTEXTS`: space-separated glob patterns of kube contexts the cluster targets refuse to touch.
- Acceptance test 43: every Argo Workflows image in the workflow plane and its `--executor-image` must be v4.0.15 or newer. It skips when there is no workflow plane and is part of the build add-on tests in cluster mode.
- CI: `check` (pull requests and main) runs `bash -n`, shellcheck, and `make demo` with 17 acceptance tests on amd64 and arm64. `acceptance` (weekly, by hand, and on changes to the install or CI scripts) runs the full install with both clusters, GitOps and FinOps, and all 42 acceptance tests on both. See the README for what this covers.

### Security

- The local install now passes `--set argo-workflows.images.tag=v4.0.15` to the workflow plane chart. The chart default v4.0.8 still trusts the compromised eMudhra certificate authorities. The live cluster install already did this.

### Changed

- The tests and the kit now run on amd64 as well as arm64 (Linux, GitHub Actions runners).
- `scripts/with-cluster-lock.sh` reads a stale lock's age on Linux and macOS.
- 17 shellcheck warnings fixed (grep -q after a pipe under pipefail, unused variables, `cd` without a fallback). `make check` now also covers `tests/lib` and `scripts/ci`.
- README and the multi-cluster steps: run `make platform` before `make up-prod`, then `scripts/move-production-env.sh`.
- The server-side apply field manager and the annotation key are now `starter-kit`.
- `make platform` works on a cluster without the `prod` data plane (single-dataplane overlay).

### Known limits

- The upstream paketo builder works on amd64 and fails on arm64. The golden paths allow only `dockerfile-builder`.
- The observer MCP resource keeps its localhost audience in ThunderID on a live cluster (see `docs/learn/cluster-install.md`).
- The CiliumNetworkPolicy that lets host-network Fluent Bit reach OpenSearch covers Cilium only.
