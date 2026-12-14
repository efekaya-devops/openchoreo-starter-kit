# M3 overview: self-service, migration, hardening

What M3 added and how each piece is proven. Runtimes come from one full suite
run on 2026-12-12 (the `make acceptance` loop over `tests/acceptance/*.sh`,
under the cluster lock, each test timed to 0.1 s): 40 tests, 40 `[PASS]`,
0 `[FAIL]`, 742 s in total. Every test prints exactly one result line.

## Console self-service

| What it proves | Manifest / script | Test | Runtime |
|---|---|---|---|
| The Create button: a scaffolder task with the user's token creates a working `http-service` component | `tests/lib/console.sh` | 31 | 41.2 s |
| Worker, cronjob and web-frontend golden paths from the console; titles `Golden path: ...` | `platform/golden-paths/` | 32 | 48.6 s |
| Visibility chosen in the form: `external` gets a gateway route, `project` does not | - | 33 | 42.1 s |
| A secret chosen in the form reaches the pod as an env var | `platform/samples/secrets/console-secretreference.yaml` | 34 | 17.7 s |
| A Postgres Resource from the console goes Ready, with the console's binding call | - | 35 | 21.2 s |
| Matrix: per capability, console create / change later / platform team only (docs only, no test of its own) | `docs/learn/self-service.md` | - | - |

## Namespaces and migration

| What it proves | Manifest / script | Test | Runtime |
|---|---|---|---|
| Create and remove a team namespace for any name on the shared data plane | `scripts/new-namespace.sh` | 36 | 48.1 s |
| Move a workload to another namespace on the same environment: copy, verify, cut over; source untouched on failure | `scripts/migrate-workload.sh` | 37 | 86.3 s |
| Migration copies SecretReferences and refuses `--cutover` while another workload depends on the component | `scripts/migrate-workload.sh` | 38 | 120.6 s |

## Hardening and release

| What it proves | Manifest / script | Test | Runtime |
|---|---|---|---|
| Golden paths render non-root, read-only root, no capabilities, no service account token, and still run | `platform/golden-paths/` | 39 | 30.1 s |
| App namespaces enforce Pod Security `baseline`; a privileged pod is refused | `platform/base/project-default.yaml`, `platform/projects/` | 40 | 1.1 s |
| Install options come from `profiles/*.env` | `profiles/`, `Makefile` | 41 | 0.1 s |

## Open after M3

- Wiring Postgres to a component from the console is not verified (Dependencies tab by source reading only); the platform team adds `dependencies.resources` (docs/learn/self-service.md).
- Migration cannot follow cross-namespace dependencies: no `namespace` field on `workload.spec.dependencies.endpoints` (docs/learn/migration.md, measured).
- The multi-environment branch of `migrate-workload.sh` has not run live (docs/learn/migration.md).
- The v1.4 (OpenRiti) upgrade waits for the v1.4.0 release.
