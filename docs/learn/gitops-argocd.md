# GitOps with Argo CD and an in-cluster Gitea

`make gitops` installs Gitea and Argo CD on the k3d cluster `openchoreo` and
puts `platform/base/` under Git control: what is committed in Gitea is what
runs.

## Why these two

- Argo CD is the chosen GitOps tool. Upstream documents only Flux; Argo CD is
  "Coming soon" in https://github.com/openchoreo/sample-gitops
  (checked December 2026).
- The GitOps repo lives in the cluster as Gitea, so the kit needs no external Git host. Gitea has a PR API (documented upstream, not tested here).

## What is installed

| Part | Version | Where |
|---|---|---|
| Argo CD (non-HA `manifests/install.yaml`) | v3.6.3 (released 2026-11-24, `gh api repos/argoproj/argo-cd/releases`) | namespace `argocd` |
| Gitea (image `gitea/gitea:28.3.0-rootless`, sqlite, 1 replica, 1 Gi `local-path` PVC) | 28.3.0 (released 2026-11-01, `gh api repos/go-gitea/gitea/releases`) | namespace `gitops` |
| Gitea org / repo | `platform` / `gitops`, branch `main` | `http://gitea-http.gitops.svc:3000/platform/gitops.git` |
| Application `platform-base` | automated sync, selfHeal on, prune off, path `platform/base` | namespace `argocd` |

Files: `scripts/install/gitops.sh`, `platform/gitops/gitea.yaml`,
`platform/gitops/repo-secret.yaml.tmpl`,
`platform/gitops/application-platform-base.yaml.tmpl`. The two `.tmpl` files
are not `*.yaml` because `make check` dry-runs every `*.yaml` and the
Application CRD does not exist before `make gitops`.

The script is idempotent: a second run took 5 s and changed nothing (measured).
It seeds the repo only while it is empty, so it never overwrites commits made
in Gitea.

## Secrets

- Gitea admin: Secret `gitops/gitea-admin` (user `gitea-admin`, random 32-hex
  password from `openssl rand -hex 16`), created on first run.
- Argo CD reads Gitea with a token (scope `read:repository`) held only in
  Secret `argocd/gitops-repo`. The token is piped from the Gitea API into
  `kubectl apply` and never written to disk or the repo.
- Argo CD admin: Secret `argocd/argocd-initial-admin-secret` (created by Argo CD).

## Log in

No ingress; use port-forwards.

```bash
export KUBECONFIG=$HOME/.kube/k3d-openchoreo.yaml
# Gitea: http://localhost:3000
kubectl -n gitops port-forward svc/gitea-http 3000:3000 &
kubectl -n gitops get secret gitea-admin -o jsonpath='{.data.password}' | base64 -d   # user: gitea-admin
# Argo CD: https://localhost:8080 (self-signed), user: admin
kubectl -n argocd port-forward svc/argocd-server 8080:443 &
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

## Measured (2026-12-13, Colima 10 GiB, both k3d clusters running, other workloads running)

Method as test 25: `MemAvailable` read from inside `k3d-openchoreo-server-0`
(`bash scripts/check-memory.sh after`, GO needs at least 512 MiB).

- Install time: 87 s from nothing (`make gitops`, images pulled, first run).
- `MemAvailable`: 3179 MiB before, 1871 MiB right after the install, 2012 MiB
  a few minutes later. Other work runs on the same VM, so the delta
  (about 1.2 GiB) is noisy. After: `check-memory.sh after` printed GO at 2084 MiB.
- Per pod, `kubectl top pods` about a minute after install: application-controller
  430 Mi, repo-server 53 Mi, server 43 Mi, applicationset-controller 25 Mi,
  notifications-controller 23 Mi, dex-server 21 Mi, redis 5 Mi, gitea 97 Mi.
  About 700 Mi in total.
- Nothing was slimmed: it fits.
  dex and notifications are unused here but kept (about 45 Mi).

## How the sync works

Argo CD polls Gitea. Upstream defaults are `timeout.reconciliation: 120s` plus
`jitter: 60s`, so a change can take up to 180 s
(`docs/operator-manual/argocd-cm.yaml` lines 384-401 at tag v3.6.3). The script
sets 30 s plus 30 s jitter in `argocd-cm` and restarts repo-server and the
application-controller (upstream says both must restart after changing it).
Test 44 measured the commit-to-cluster delay at 18, 52, 28 and 37 s over four runs, and
34, 37 and 71 s for the revert in three runs (the fourth revert took about 2 minutes,
not timed exactly, still inside 180 s).

Test 44 (`tests/acceptance/44-gitops-platform-sync.sh`): Application is
Synced/Healthy; it adds annotation `starter-kit.example/gitops-test` to Environment
`development` through the Gitea contents API; within 180 s it must appear on the
cluster object; it commits the original file back and the annotation must
disappear. An exit trap restores the file if the test fails midway. It skips when
the `argocd` namespace does not exist, like test 25 skips without a prod cluster.

## `make platform` and Argo CD

Measured: after Argo CD synced, `make platform` (server-side apply with
`--force-conflicts`, manager `starter-kit`) left the Application
Synced/Healthy; both managers appear in `managedFields` of Environment
`development`. They do not fight while Git and `platform/base/` hold the same
content. Not tested: `make platform` while Gitea and the working tree differ;
then the last writer wins until Argo CD's next self-heal, so change
`platform/base/` in Gitea (the source of truth now), not with `make platform`.

## Not tested

- Restart of the cluster. A Gitea pod restart (`kubectl -n gitops rollout restart deploy/gitea`)
  was tested: test 44 passed twice afterwards, so the token and repo survive it.
- Argo CD managing objects beyond `platform/base/` (not covered).
- Webhooks from Gitea to Argo CD (not used; polling only).
