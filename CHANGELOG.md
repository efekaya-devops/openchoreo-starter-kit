# Changelog

## v0.1.0 (draft, not tagged)

Pinned to OpenChoreo (OpenRiti) 1.3.4.

### Added

- Local install in two k3d clusters with `make up` and `make up-prod`, and an acceptance suite (`make acceptance`) that checks the result.
- First look: `make preflight` and `make demo` install a light profile (no build or observability plane), apply the platform base and deploy the sample service.
- Live cluster mode: `make cluster-up`, `cluster-platform`, `cluster-smoke` and `cluster-down` install on any Kubernetes 1.34+ cluster with a LoadBalancer. Build and observability are add-ons. Tested on AKS (Cilium, 2 nodes, 32 of 32 smoke tests) and on k3d with MetalLB (29 of 29 without observability).
- Install profiles in `profiles/*.env` (version, cluster name, add-ons, OpenSearch CPU request).
- `STARTER_KIT_DENY_CONTEXTS`: space-separated glob patterns of kube contexts the cluster targets refuse to touch.
- Acceptance test 43: every Argo Workflows image in the workflow plane and its `--executor-image` must be v4.0.15 or newer. It skips when there is no workflow plane and is part of the build add-on tests in cluster mode.

### Security

- The local install now passes `--set argo-workflows.images.tag=v4.0.15` to the workflow plane chart. The chart default v4.0.8 still trusts the compromised eMudhra certificate authorities. The live cluster install already did this.

### Changed

- The server-side apply field manager and the annotation key are now `starter-kit`.
- `make platform` works on a cluster without the `prod` data plane (single-dataplane overlay).

### Known limits

- Tested on arm64 only. See the README.
- The observer MCP resource keeps its localhost audience in ThunderID on a live cluster (see `docs/learn/cluster-install.md`).
- The CiliumNetworkPolicy that lets host-network Fluent Bit reach OpenSearch covers Cilium only.
