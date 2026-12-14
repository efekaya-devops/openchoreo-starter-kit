# Multi-cluster: second data plane `prod`

Goal: know whether a second k3d cluster (data plane `prod`) fits on this
machine, and if so register it as a second data plane per upstream
`install/k3d/multi-cluster/`. The script starts with a go/no-go check and
**stops without creating anything if the answer is NO-GO**. Moving the Environment
`production` to the `prod` plane depends on this being GO.

Outcome: the first run (VM 8 GiB) was NO-GO and
created nothing. After the VM was raised to 10 GiB (`colima start --memory 10`)
the gate said GO and the second cluster was built. It is
**running**: cluster `openchoreo-prod`, `ClusterDataPlane prod`.

## Memory before (measured 2026-12-12, VM 10 GiB)

Output of `bash scripts/check-memory.sh before` (exit 0). Measured:

```
== VM memory (read from inside k3d-openchoreo-server-0) ==
MemTotal:     10161612 kB (9923 MiB)
MemAvailable: 5119276 kB (4999 MiB)

== docker stats --no-stream (k3d containers) ==
k3d-openchoreo-serverlb: 28.72MiB / 9.691GiB (0.29%)
k3d-openchoreo-server-0: 6.204GiB / 9.691GiB (64.02%)

== kubectl top node ==
NAME                      CPU(cores)   CPU(%)   MEMORY(bytes)   MEMORY(%)   
k3d-openchoreo-server-0   209m         5%       6364Mi          64%         

GO: MemAvailable 4999 MiB >= 2560 MiB (mode before)
```

The earlier NO-GO run (VM 8 GiB, 2026-12-12 04:55) had MemAvailable 2246 MiB
< 2560 MiB.

## Memory after (measured 2026-12-12)

Output of `bash scripts/check-memory.sh after` with both clusters up and the
agent connected (exit 0):

```
== VM memory (read from inside k3d-openchoreo-server-0) ==
MemTotal:     10161612 kB (9923 MiB)
MemAvailable: 3100980 kB (3028 MiB)

== docker stats --no-stream (k3d containers) ==
k3d-openchoreo-prod-tools: 2.695MiB / 9.691GiB (0.03%)
k3d-openchoreo-prod-serverlb: 7.324MiB / 9.691GiB (0.07%)
k3d-openchoreo-prod-server-0: 1.503GiB / 9.691GiB (15.51%)
k3d-openchoreo-serverlb: 20.09MiB / 9.691GiB (0.20%)
k3d-openchoreo-server-0: 5.42GiB / 9.691GiB (55.93%)

== kubectl top node ==
NAME                      CPU(cores)   CPU(%)   MEMORY(bytes)   MEMORY(%)   
k3d-openchoreo-server-0   207m         5%       5537Mi          55%         

GO: MemAvailable 3028 MiB >= 512 MiB (mode after)
rc=0
```

Measured: the prod server container holds about 1.5 GiB, inside the 1.2 to
1.8 GiB estimate. MemAvailable fell from 4999 to 3028 MiB (-1.97 GiB); that
drop also includes page cache and the first cluster's own movement, so it is
an upper bound for the cost of the second cluster. Not measured: behaviour
under a build running at the same time as both clusters.

## What `make up-prod` does

`scripts/install/prod-dataplane.sh` (idempotent, needs `make up` first):

1. Exposes the control-plane cluster-gateway (below).
2. Creates k3d cluster `openchoreo-prod` from `platform/multicluster/config-prod.yaml`
   with `K3D_FIX_DNS=0` (Colima). Its kubeconfig is `~/.kube/k3d-openchoreo-prod.yaml`,
   context `k3d-openchoreo-prod`; never merged into `~/.kube/config`.
3. Installs Gateway API CRDs, cert-manager, External Secrets, kgateway, a CoreDNS
   rewrite, the `cluster-gateway-ca` ConfigMap (copied from the first cluster),
   OpenBao in dev mode and the data-plane chart (1.3.4, same pins as `install.sh`).
   No observability or workflow plane on prod (memory).
4. Applies `ClusterDataPlane prod` on the first cluster. The manifest is generated
   by the script because the agent CA is specific to the cluster; it does not
   belong in `platform/base/`.

Tear down: `make down` deletes both clusters and both kubeconfigs
(`docs/learn/teardown.md`). Only the prod cluster:
`k3d cluster delete openchoreo-prod && rm ~/.kube/k3d-openchoreo-prod.yaml`
(then `kubectl delete clusterdataplane prod` on the first cluster, otherwise
the plane stays registered with no agent).

## Why the cluster-gateway had to be exposed

The first cluster's gateway had one listener (`http:8080`) and no TLS
passthrough, and the cluster-gateway certificate only covered the in-cluster
service names. An agent in another cluster has to reach the gateway from outside
and verify its certificate. `platform/multicluster/values-cp-gateway.yaml`
enables `clusterGateway.tlsRoute`, which makes the chart add the
`tls-passthrough` listener (port 8443, host `cluster-gateway.openchoreo.localhost`)
and a TLSRoute, and adds that host to the certificate `dnsNames` (a Helm list is
replaced, so the two existing names are repeated). The k3d load balancer already
published 8443. Command (what the script runs when the listener is missing):

```
helm upgrade openchoreo-control-plane oci://ghcr.io/openchoreo/helm-charts/openchoreo-control-plane \
  --version 1.3.4 --namespace openchoreo-control-plane --reuse-values --force-conflicts \
  -f platform/multicluster/values-cp-gateway.yaml
```

Things found on the live system (measured), which the upstream docs did not say:

- `--force-conflicts` is needed. Helm 4 uses server-side apply and the
  `cluster-gateway-ca` ConfigMap was created by `install.sh` with `kubectl apply`.
- That upgrade **resets the ConfigMap `cluster-gateway-ca` in the control-plane
  namespace to the chart's placeholder text**. `install.sh` fills it in after the
  install; the script fills it in again. Without that, a new agent fails with
  `no valid certificates found`.
- The certificate is re-issued with the new names (same CA, existing agents keep
  working) but the cluster-gateway pod only reads it at start, so the script
  restarts the deployment. Agents of the first plane reconnect by themselves.

## How the second plane is identified

By `planeID`. The chart default is `default`; prod sets `clusterAgent.planeID=prod`
in the Helm values and `spec.planeID: prod` in the `ClusterDataPlane`. Both agents
dial the same gateway URL, `wss://cluster-gateway.openchoreo.localhost:8443/ws`;
the gateway tells them apart by `planeID` and the agent's client certificate, which
the `clientCA` in the `ClusterDataPlane` must match.

## Ports

| What | First cluster | Prod cluster |
| --- | --- | --- |
| Kubernetes API (host) | 6550 | 6551 |
| Data-plane gateway (host) | 19080 | 19081 (maps to 19080 in the cluster) |
| Cluster-gateway (host) | 8443 | none, prod is a client |

The `ClusterDataPlane prod` still says `http` port 19080: that is the in-cluster
gateway port; the host port is 19081.

## Colima gotchas (measured)

- `host.k3d.internal` was missing from the CoreDNS `NodeHosts` of **both** clusters
  (measured) and the CoreDNS rewrite sends `*.openchoreo.localhost` to that name.
  On the first cluster this broke test 11 (observer: `lookup
  api.openchoreo.localhost ... no such host`, so logs queries fail with an authz
  error) after the Colima restart. My reading (inferred, not proven): k3d adds the
  entry at cluster create and k3s rewrites `NodeHosts` when the node restarts
  (VM restart for the first cluster, my `docker restart` for prod). The script now
  appends `<docker network gateway> host.k3d.internal` to `NodeHosts` on both
  clusters if it is missing, so re-running `make up-prod` also repairs the first
  cluster after a VM restart. CoreDNS reloads `NodeHosts` itself.
- CoreDNS only imports `coredns-custom` at start: the script restarts it after
  applying the ConfigMap.
- A second k3s node needs more inotify instances than the VM default of 128
  ("too many open files", containerd never starts). I raised it to 1024 in the
  VM with a privileged container (`echo 1024 > /proc/sys/fs/inotify/max_user_instances`).
  It does not survive a `colima stop`/`start`, so `prod-dataplane.sh` sets it
  on every run (`make up-prod` after a VM restart restores it).
- The upstream OpenBao `setup.sh` can call `kubectl wait` before the pod exists
  ("no matching resources found"); the script retries it.

## Go/no-go rule

`scripts/check-memory.sh before|after` reads VM-wide memory from inside the
first k3d container (`docker exec k3d-openchoreo-server-0 grep -E
'MemTotal|MemAvailable' /proc/meminfo`), plus `docker stats --no-stream` for
the k3d containers and `kubectl top node`.

The thresholds are **decisions, not measurements**:

- `before`: GO only if MemAvailable >= 2560 MiB. That is the upper estimate
  for a second cluster (1.2-1.8 GiB, itself an estimate) plus 0.7 GiB margin.
- `after`: GO only if MemAvailable >= 512 MiB, the floor below which the
  kernel starts killing processes inside the VM.

Exit 2 = NO-GO. If it is NO-GO before, nothing is created. If it is NO-GO after,
delete the prod cluster again. Raising Colima memory or scaling down the
observability plane are your decisions.

Test `tests/acceptance/25-second-data-plane.sh` skips when no prod cluster exists
(so `make acceptance` stays green on a machine without it). With one, it asserts
`clusterdataplane/prod` is connected, all prod pods are Running/Completed and
`check-memory.sh after` is GO.

The production binding of every Project is created automatically, so its
namespace appears on the prod cluster without a hand-made step:
[project-bindings.md](project-bindings.md).
