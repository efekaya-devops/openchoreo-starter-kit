# Cost insight: OpenCost per namespace and project

`make finops` installs the FinOps module (OpenCost plus a small adapter) into the
observability plane of the k3d cluster `openchoreo`. The observer then answers
`query_costs` and `query_recommendations`, and the console has a Cost Insights page.
Test: `tests/acceptance/52-cost.sh`.

## What is installed

| Part | Version | Source |
|---|---|---|
| Helm chart `finops-opencost` | 0.2.1 (tag `finops-opencost-0.2.1`, committed 2026-10-22) | `oci://cr.openchoreo.dev/openchoreo/helm-charts/finops-opencost`; compatibility table in https://github.com/openchoreo/community-modules/tree/main/finops-opencost: OpenChoreo v1.3.x takes module 0.2.x (we run 1.3.4) |
| OpenCost | 1.121.1 (released 2026-08-05), via upstream chart `opencost` 2.5.30 (2026-08-25) | measured: `kubectl get deploy opencost -o jsonpath` image; release dates from `api.github.com/repos/opencost/...` |
| Adapter `finops-opencost-adapter` | 0.2.1 | measured, same command |

Namespace `openchoreo-observability-plane`. Files: `scripts/install/finops.sh`, `make finops`.
Idempotent (`helm upgrade --install`); the version is pinned in the script. Module page:
https://openchoreo.dev/ecosystem/finops-opencost/ (links to the community-modules repo).

**No second Prometheus.** Upstream chart README (main branch) and values (identical at tag 0.2.1, `diff`): the chart's default
values point OpenCost at `openchoreo-observability-prometheus:9091` in the observability plane,
which `--with-observability` already installs (measured: service exists), and add a `ServiceMonitor` so that Prometheus
scrapes OpenCost. The observer already had `FINOPS_ADAPTER_URL=http://finops-adapter:9101`
(`kubectl -n openchoreo-observability-plane get cm observer-config`), so nothing else is patched.
Requests/limits are the chart's: OpenCost 50m/90Mi (limit 200m/200Mi), adapter 20m/50Mi
(limit 50m/70Mi). Not changed.

## What is shown

Per component, for a namespace, environment and time window (the tool needs `namespace`,
`environment`, `start_time`, `end_time`; `project` and `component` narrow it):
`cpuCost`, `memoryCost`, `efficiency` (usage against what is requested), with the project and
environment of the component. `query_recommendations` returns the same components with current
requests/limits next to recommended ones. Source of the fields: measured, test 52 and
`tools/call` on `http://observer.openchoreo.localhost:11080/mcp` (token as in
`docs/learn/agent-mcp.md`, with `resource` set to the observer URL).

Measured sample (2026-12-13, window 1 h, about 15 min of OpenCost data, namespace `default`,
environment `development`, 10 records; project `other` is shown in the same namespace):

| component | project | cpuCost | memoryCost | efficiency |
|---|---|---|---|---|
| hello | default | 0.00022 | 0.00007 | 0.0014 |
| built | default | 0.00022 | 0.00007 | 0.0031 |
| other-svc | other | 0.00022 | 0.00007 | 0.0016 |

Example recommendation (measured, `secretdemo`): request 100m CPU / 256Mi against a
recommendation of 10m / 15Mi, the adapter's floors (chart README: 95th percentile plus 20%
headroom, floors 10m and 15Mi).

## Where in the console

- `http://openchoreo.localhost:8080/cost-insights`: page titled "Cost Insights". Measured: the route `page:openchoreo-observability/cost-insights` with
  `path:"/cost-insights"` is in the console bundle (`/static/main.*.js`).
- The same bundle has a `cost-analysis` entity page and a `project-cost-analysis` view
  (names only; not opened).
- The page calls `GET <observer>/api/v1alpha1/costs/namespaces/{ns}/environments/{env}?project=&component=&startTime=&endTime=`
  (read from the bundle). Test 52 calls that path with a project filter and expects items.
- Not tested: what the page looks like in a browser. No browser ran here. The console is a
  single-page app, so `GET /cost-insights` answers 200 for any path (measured: `/nonexistent-xyz`
  answers 200 too). That 200 alone only proves the console is up; the bundle grep and the REST
  call carry the evidence.

## Measured cost

Colima VM 10 GiB, both k3d clusters, Argo CD and Gitea running. `MemAvailable` read inside
`k3d-openchoreo-server-0` (`/proc/meminfo`, same as `scripts/check-memory.sh`), 2026-12-13:

| | MemAvailable (MiB) |
|---|---|
| before, 5 samples 6 s apart (finops uninstalled for 60 s) | 2009, 2008, 2003, 1933, 1926 |
| after install, 5 samples | 1918, 1900, 1916, 1889, 1896 |
| first install, before / after | about 1970 / 1790 (3 samples each, one measurement 1 min after install) |

So the VM gives up roughly 60 to 180 MiB; the noise between samples is about 80 MiB, so do not
read more precision into it. Pod working set (`kubectl top pod`): OpenCost 57-62 Mi, adapter
3-4 Mi, and the observability Prometheus grew from 519 Mi to 608 Mi (more series). Verdict:
`scripts/check-memory.sh after` stays GO (floor 512 MiB; about 1.9 GiB left). `make finops`
refuses to run below that floor.

Install time: `make finops` took 14-20 s (measured with `time`, images pulled on the first run).
First non-empty `query_costs`: empty 2 min 23 s after the first install, non-empty 3 min 42 s
after it (single run, polled by hand); OpenCost reads only samples Prometheus holds from the moment
Prometheus scrapes OpenCost. After a reinstall the data was there at once, because Prometheus kept
the history. Test 52 polls up to 10 min for this reason.

## Caveat: the prices are OpenCost defaults

On k3d there is no cloud bill. The chart enables OpenCost custom pricing:
`CPU: 0.04`, `RAM: 0.005`, `storage: 0.0001` (`helm/values.yaml`, chart 0.2.1; OpenCost
interprets CPU as a price per core-hour and RAM per GiB-hour, upstream docs, not re-checked).
The numbers are a relative measure (which component costs more, which is over-provisioned),
not money. Real prices need `opencost.opencost.customPricing.costModel` or a cloud provider
integration: not tested. The values are tiny because the k3d components request 100m CPU and
OpenCost has minutes of history.

Also seen (measured, OpenCost logs): warnings `pvc missing for pvc allocation query` and
`found minutes for key that does not exist` for gateways. Storage costs are not part of the
records the tool returns (fields above). Early `allocation/compute` calls returned small negative
costs for the first minutes; later records were positive. Cause not investigated.

## Not tested

- Cost per project over days, `granularity` buckets, `query_recommendations` quality.
- The `finops-agent` (`FINOPS_AGENT_ENABLED=false` in `observer-config`): not installed.
- Upgrade to OpenChoreo 1.4: module 0.3.x per the compatibility table, not tried.
- Uninstall: `helm uninstall finops-opencost -n openchoreo-observability-plane` (done once here; leftovers
  such as the ServiceMonitor were not checked).
