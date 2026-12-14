# Local changes to the vendored install.sh

Upstream: OpenRiti (OpenChoreo) v1.3.4 `install/k3d/k3d-install.sh`. Re-apply these when re-vendoring (v1.4).

| Where | What | Why |
|---|---|---|
| `observability-logs-opensearch` helm call | `--set openSearch.resources.requests.cpu="${OPENSEARCH_CPU_REQUEST:-200m}"` | Lower OpenSearch CPU request so it fits the local VM; the value now comes from `profiles/*.env` |
| Header comment (line 3) | "Unmodified" replaced by a pointer to this file | The script is no longer unmodified |

Not patched, but version-pinned outside the profile: `scripts/install/prod-dataplane.sh` hardcodes `OC_VERSION="1.3.4"` (and its own chart versions). Change it by hand when upgrading.
