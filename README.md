# OpenChoreo starter kit

[![check](https://github.com/efekaya-devops/openchoreo-starter-kit/actions/workflows/check.yml/badge.svg)](https://github.com/efekaya-devops/openchoreo-starter-kit/actions/workflows/check.yml)

![Creating a service from a golden path in the OpenChoreo console until it answers](docs/img/demo.gif)

Try OpenChoreo (OpenRiti) on your laptop in a few minutes, or install it on your own
Kubernetes cluster. The full local install runs in two k3d clusters: a control-plane cluster
with a development and a staging data plane, and a separate `prod` cluster that serves the
`production` environment. A component is promoted from development to staging to production
across clusters. Developers create components, workers, cronjobs, web frontends and Postgres
resources from the console. An acceptance suite checks all of it against the running clusters.

Pinned to OpenChoreo 1.3.5. Credentials are upstream dev defaults (for example the OpenBao dev
token `root`): this kit is for trying OpenChoreo, not for production.

## First look (local)

Requirements: Docker with at least 4 GiB of VM memory, `k3d`, `kubectl`, `helm`, `curl` and
`jq`. Tested on macOS (Apple silicon) with Colima.

```
make preflight PROFILE=demo
make demo
```

`make demo` installs the control plane and one data plane (no build or observability plane),
applies the platform base, deploys the sample service `hello` and checks that it answers. It
took 166 seconds on an Apple silicon Mac with the container images already downloaded; the
first run also downloads them. Then open the console at `http://openchoreo.localhost:8080` and
log in as `admin@openchoreo.dev` / `Admin@123` (an upstream dev default, local only).

Remove it with `make down`. More in [docs/learn/first-look.md](docs/learn/first-look.md).

## On your own cluster

Requirements: Kubernetes 1.34 or later, LoadBalancer support, NetworkPolicy enforcement, a
default StorageClass, cluster-admin rights and outbound internet access.

```
make cluster-up CONTEXT=<your-context>
make cluster-platform CONTEXT=<your-context>
make cluster-smoke CONTEXT=<your-context>
```

`CONTEXT` is required on purpose, so the kit never installs into your current context by
accident. Add `ADDONS=build,observability` to `make cluster-up` for the build and observability
planes. Hosts use nip.io names and a self-signed CA, so the browser shows a certificate warning.
This is for trying OpenChoreo, not production: OpenBao runs in dev mode and the credentials are
the upstream defaults. Remove it with `make cluster-down CONTEXT=<your-context>`.
Tested with OpenChoreo 1.3.4 on AKS (2 nodes of 4 vCPU and 16 GiB, Cilium dataplane): `cluster-up` with both add-ons
took 6 minutes and the smoke suite passed 32 of 32 tests in 14 minutes.
Details in [docs/learn/cluster-install.md](docs/learn/cluster-install.md).

## Full local install

The rest of this README covers the full local install with both clusters and the acceptance
suite.

### Requirements

Tested in CI on Linux (amd64 and arm64) with OpenChoreo 1.3.5, and on macOS (Apple silicon) with
Colima with 1.3.4. The upstream install script is identical for both versions.

- Docker with a Linux VM of **10 GiB** memory (`colima start --memory 10 --cpu 4`). Measured:
  the first cluster uses 5.4 to 6.2 GiB, the `prod` cluster about 1.5 GiB. `make up-prod` refuses
  to start when less than 2.5 GiB of VM memory is available (`scripts/check-memory.sh`).
  Details in `docs/learn/multi-cluster.md`.
- `k3d` (tested 5.9.0), `kubectl` (1.35), `helm` (4.0), `curl`, `jq`.
- Optional: `shellcheck` (used by `make check` when present).
- Free host ports 8080, 19080, 19081 (the gateways and the console).

The kubeconfig is written to `~/.kube/k3d-openchoreo.yaml` and never merged into
`~/.kube/config`. The Makefile exports it as `KUBECONFIG`, so your default context is untouched.
Export the same variable in your shell when you run `kubectl` by hand.

### Steps

Run them in this order from this directory.

| Step | What it does |
|---|---|
| `make up` | Creates the k3d cluster `openchoreo` and installs cert-manager, External Secrets, kgateway, OpenBao, Thunder (login), and the control, data, workflow and observability planes. Skips the install when the cluster exists. Options come from `profiles/<name>.env` (`make up PROFILE=example-small` drops the observability plane). |
| `make platform` | Applies the platform base: default Project, the three Environments, the default DeploymentPipeline, the project-binding reconciler, the read-only agent role. Idempotent. Run it before `make up-prod`. |
| `make up-prod` | Optional. Creates the second cluster `openchoreo-prod` and registers it as data plane `prod`. Then run `bash scripts/move-production-env.sh` to put the `production` Environment on it. Needed for tests 06, 21, 25, 26 and 62. |
| `make check` | Shell syntax of every script, shellcheck when installed, and a server-side dry run of every manifest under `platform/`. |
| `make acceptance` | Runs `tests/acceptance/*.sh` in order, under a cluster lock, stopping at the first failure. Takes about 12 minutes on a warm cluster. |

Also available: `make gitops` (Gitea and Argo CD, test 44), `make finops` (OpenCost, test 52),
and `make down` (deletes both clusters and their kubeconfigs; never part of the suite).

Console: `http://openchoreo.localhost:8080`, user `admin@openchoreo.dev`. See `docs/learn/auth.md`.

## What the acceptance tests prove

Each test prints one `[PASS]` or `[FAIL]` line. Tests are self-contained and apply their own
prerequisites. The numbering has gaps on purpose.

| Test | Proves |
|---|---|
| 00 | All pods in the control-plane cluster are Running or Completed (suite guard) |
| 01 | `make up` is idempotent: two runs both exit 0 |
| 02 | Console, API and admin login work |
| 03 | The sample Component `hello` becomes Ready |
| 04 | `hello` is reachable through the data-plane gateway with HTTP 200 |
| 05 | `hello` is promoted to staging: Ready, route exists, HTTP 200 |
| 06 | `hello` is promoted to production with the same release |
| 07 | A container image is built through a WorkflowRun |
| 08 | The built image is deployed and answers HTTP 200 |
| 09 | `make platform` is idempotent |
| 10 | No drift between the cluster and `platform/base/` |
| 11 | Logs and metrics of a sample service are queryable in the observability plane |
| 12 | An alert rule fires after matching traffic |
| 13 | Two Projects are isolated from each other (ingress blocked both ways) |
| 14-16 | The golden paths http-service, worker, cronjob and web-frontend render the platform defaults |
| 17 | Golden paths refuse workflows and traits that are not on their allowlist |
| 18 | Endpoint visibility (external, project, namespace) is enforced |
| 19 | A workload dependency injects `HELLO_URL` and the caller reaches `hello` |
| 20-21 | Managed Postgres answers `SELECT 1`, in development, staging and production; production keeps its data |
| 22 | A SecretReference syncs a value from OpenBao into the pod environment |
| 23-24 | An agent reads components over MCP; its read-only identity is refused on write and the refusal is audited |
| 25 | The second data plane `prod` is connected, healthy, and the VM has memory left |
| 26 | `hello` in production runs on the `prod` cluster and answers through its gateway |
| 31-35 | The console creates a service, golden-path workloads, an external endpoint, a secret-backed env var and a Postgres resource end to end |
| 36 | `scripts/new-namespace.sh` creates and removes a team namespace |
| 37-38 | `scripts/migrate-workload.sh` moves a workload between namespaces, carries its secret, and refuses to strand a dependant |
| 39 | Golden paths render a restricted security context and still run |
| 40 | App namespaces enforce Pod Security `baseline` |
| 41 | Install options come from the profile; a missing profile fails |
| 43 | The workflow plane runs Argo Workflows v4.0.15 or newer (skips without the build add-on) |
| 44 | Argo CD syncs `platform/base` from the in-cluster Gitea and applies a Git change |
| 52 | OpenCost answers `query_costs` and the console cost page returns 200 |
| 62 | Every Project gets a binding for every Environment automatically, and loses it on delete |

Tests 25 and 26 skip without `make up-prod`, test 44 without `make gitops`, test 52 without `make finops`.
`docs/learn/acceptance-tests.md` has the longer list and `docs/learn/` one note per topic.

## What CI covers

Both workflows run on GitHub-hosted Linux runners with 4 vCPU and 16 GB, on `ubuntu-latest`
(amd64) and `ubuntu-24.04-arm` (arm64). Tool versions are pinned in `scripts/ci/tools.sh`
(k3d 5.9.0, kubectl 1.35.0, helm 4.0.4, shellcheck 0.12.0), and every action is pinned to a commit.

| Workflow | When | What runs |
|---|---|---|
| `check` | pull requests, push to main | `bash -n` and `shellcheck -S warning` on every script; `make demo` (control and data plane, no build or observability plane) and 17 tests: 00, 02 to 05, 09, 10, 13 to 16, 18, 19, 36, 39, 40, 41. About 8 minutes. |
| `acceptance` | weekly (Monday), by hand, and on pull requests that touch the install or CI scripts | The full install: `make up`, `make platform`, `make up-prod` with `move-production-env.sh`, `make gitops`, `make finops`, then all 42 tests in `tests/acceptance`, including builds (07, 08), observability (11, 12), the console tests 31 to 35 (they call the console API, no browser), both clusters (06, 21, 25, 26, 62), Argo CD (44) and OpenCost (52). About 40 minutes. |

Run of 2026-12-30, OpenChoreo 1.3.5: 42 of 42 passed on amd64 (install 573 s, tests 1349 s) and on
arm64 (install 680 s, tests 1331 s). What CI does not cover: a real browser (no test drives one), the
`cluster-*` targets on a live cloud cluster (checked by hand on AKS only), macOS and Colima, a
10 GiB VM (the runners have 16 GB), and any OpenChoreo version other than the pinned one.

## Known limits

- The upstream `paketo-buildpacks-builder` workflow works on amd64 but fails on arm64, so the golden
  paths allow only `dockerfile-builder`, which works on both (`docs/learn/workflow-runs.md`).
- One VM of 10 GiB is the floor for both clusters. A build running next to both clusters was not measured.
- The `prod` cluster has no observability or workflow plane.
- Colima forgets a network setting on restart; `prod-dataplane.sh` sets it again (`docs/learn/multi-cluster.md`).
- Migration does not follow cross-namespace dependencies, and the multi-environment branch of
  `migrate-workload.sh` has not run live (`docs/learn/migration.md`).
- OpenChoreo 1.4 changes endpoints and some APIs. `docs/learn/upgrade-v1.4.md` lists what breaks; this kit stays on 1.3.5.
- Credentials are upstream dev defaults for a local machine. Do not expose these clusters.

Background and help: https://efekaya.io

## Feedback

Install failed or a test didn't pass? [Open an issue](https://github.com/efekaya-devops/openchoreo-starter-kit/issues/new?template=install-problem.yml) with the `make check` output. Questions and ideas go in [Discussions](https://github.com/efekaya-devops/openchoreo-starter-kit/discussions).

## License

Apache-2.0, see the LICENSE file in the repository root.
