# Local changes to the vendored install.sh

Upstream: OpenRiti (OpenChoreo) v1.3.5 `install/k3d/k3d-install.sh`. Re-apply these when re-vendoring (v1.4). The v1.3.5 script is byte-identical to v1.3.4 (checked with `diff`), so the patches below are unchanged by the bump.

| Where | What | Why |
|---|---|---|
| `observability-logs-opensearch` helm call | `--set openSearch.resources.requests.cpu="${OPENSEARCH_CPU_REQUEST:-200m}"` | Lower OpenSearch CPU request so it fits the local VM; the value now comes from `profiles/*.env` |
| `create_cluster` | Wait up to 120 s for `/readyz` after `k3d cluster create` | The first helm call sometimes got `EOF` from a k3s API that was not up yet (seen on a fresh `make demo`) |
| `ARGO_WORKFLOWS_TAG`, `install_workflow_plane` helm call | `--set argo-workflows.images.tag=v4.0.15` | The chart default v4.0.8 still trusts the compromised eMudhra certificate authorities; the OpenRiti upgrade guide says to pass v4.0.15. Test 43 checks it |
| `create_cluster`, cluster-exists check; `colima` check | `grep -q` after a pipe became `grep ... >/dev/null` (2 places) | shellcheck SC2337: with `pipefail`, `grep -q` can end the pipe early and give a false result |
| Header comment (line 3) | "Unmodified" replaced by a pointer to this file | The script is no longer unmodified |

Not patched, but version-pinned outside the profile: `scripts/install/prod-dataplane.sh` hardcodes `OC_VERSION="1.3.5"` (and its own chart versions). Change it by hand when upgrading.
