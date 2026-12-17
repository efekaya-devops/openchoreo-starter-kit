# Live cluster install: `make cluster-up`

The kit normally runs on local k3d (`make up`). Live cluster mode installs the same OpenChoreo (OpenRiti) 1.3.4 on a Kubernetes cluster you already have: GKE, EKS, AKS, DOKS, k3s or self-managed. All planes go into that one cluster.

The script is `scripts/cluster/install.sh`. It follows the upstream v1.3.x guide "Run OpenChoreo in Your Environment", Steps 1 to 7, with the same chart versions. It is not a copy of the k3d installer.

## Tested on

**AKS** (2026-12-17): Kubernetes 1.36.6, Azure CNI overlay with the Cilium dataplane, 2 nodes Standard_D4as_v7 (4 vCPU, 16 GiB), reached directly from the laptop.

| Step | Time | Result |
|---|---|---|
| `az aks create` (1 node) | 282 s | |
| `make cluster-up ADDONS=build,observability` | 361 s on a fresh cluster, 156 s for a rerun | all pods Running |
| `make cluster-smoke ADDONS=true` | 850 s | 32/32 passed (27 core, 2 build, 3 build and observability) |

Memory with both add-ons: 5.2 GiB on the node with OpenSearch, 1.9 GiB on the other.

**Generic cluster** (2026-12-16): k3d with Traefik and the built-in service load balancer turned off, MetalLB 0.15.2, one node, Docker VM with 10 GiB. `make cluster-up ADDONS=build` took 208 s, `make cluster-smoke ADDONS=true IN_CLUSTER_CURL=true` passed 29/29 in 887 s, node memory 3.5 GiB. The observability add-on does not fit next to another k3d cluster in a 10 GiB VM.

What these runs found, now handled by the installer:

- Chart 1.3.4 refuses its own `.invalid` placeholder URLs; the guide's Step 7 does not set `observer.controlPlaneApiUrl` and `OBSERVER_BASE_URL`.
- Fluent Bit runs on the host network, and the chart's namespace NetworkPolicy admits only pods. On a multi-node Cilium cluster Fluent Bit on the other nodes waits forever for OpenSearch. The installer adds a CiliumNetworkPolicy for port 9200 from the nodes. Other policy engines (Calico, Azure NPM) are not handled.
- AKS edits cert-manager's webhook configuration, so a Helm 4 rerun conflicts. The installer passes `--force-conflicts` to `helm upgrade` under Helm 4.
- Audit logging (API, observer, logs module) is turned on with the observability add-on, as in the k3d installer.

Not tested: EKS, GKE, and a LoadBalancer that hands every Service the same IP.

Known limit: ThunderID keeps the observer MCP resource as `http://observer.openchoreo.localhost:11080/mcp`. ThunderID seeds it on first install, before the observer has an address, so an AI agent that wants a token for the observer's MCP endpoint gets the wrong audience. The API's MCP endpoint is rewritten and works.

`IN_CLUSTER_CURL=true` runs the smoke test's HTTP calls from a pod in the cluster (namespace `starter-kit-smoke`). Use it when your machine cannot reach the LoadBalancer IPs, as with MetalLB inside Docker on macOS.

## Requirements

- Kubernetes 1.34 or newer. The script reads the server version and stops below 1.34.
- LoadBalancer support. Each plane gets a `gateway-default` Service of type LoadBalancer.
- A network plugin that enforces NetworkPolicy. Cells (one data-plane namespace per Project) are isolated only by NetworkPolicy; without enforcement, smoke test 13 fails because cross-cell traffic gets through. AKS has no policy engine by default: create the cluster with `--network-dataplane cilium` (or `--network-policy azure`/`calico`). On EKS turn on the VPC CNI network policy agent; on GKE use Dataplane V2.
- A default StorageClass. OpenBao, ThunderID and the observability plane use volumes.
- Cluster-admin. The script checks `kubectl auth can-i '*' '*' --all-namespaces`.
- Tools on your machine: `kubectl` (1.34+), `helm` (3.12+), `curl`, and `dig` or `nslookup`.
- Outbound internet from the cluster and from your machine: charts come from ghcr.io, quay.io and cr.kgateway.dev; values files and samples come from raw.githubusercontent.com at tag `v1.3.4`. The domains use nip.io, a public DNS service, so your machine must resolve `*.nip.io`. Some home routers and corporate resolvers block answers that point at private IPs (DNS rebinding protection). Then nip.io names for a private LoadBalancer IP do not resolve.
- With `--with-build`, the cluster pushes images to ttl.sh.

Node sizing: the guide gives no sizing numbers. Measured on AKS with both add-ons: pods request 3.8 CPU cores (1.6 of them for the observability plane) and use about 4.4 GiB of memory. CPU requests, not memory, are the limit: one 4 vCPU node is full before the smoke tests deploy anything, so use at least 2 nodes of 4 vCPU and 16 GiB (or one 8 vCPU node). Without the add-ons the requests drop to about 2.2 cores, so one 4 vCPU node should do (not measured on AKS).

## Usage

```bash
make cluster-up CONTEXT=my-cluster                          # control and data plane
make cluster-up CONTEXT=my-cluster ADDONS=build,observability
make cluster-platform CONTEXT=my-cluster                    # platform/base, see below
make cluster-down CONTEXT=my-cluster                        # asks first; YES=true skips the prompt
```

Or call the script directly:

```bash
scripts/cluster/install.sh --context <ctx> [--with-build] [--with-observability] [--domain-ip <ip>] [--eks]
```

`CONTEXT` is required. Every `kubectl` and `helm` call passes it explicitly, so your current context does not matter. To protect clusters the kit must never touch, set `STARTER_KIT_DENY_CONTEXTS` to space-separated glob patterns, for example `export STARTER_KIT_DENY_CONTEXTS="*prod* my-shared-cluster"`. The Makefile targets and both scripts refuse a matching context.

The Makefile exports the k3d kubeconfig for the local targets. The `cluster-*` targets do not use it. They run with `KUBECONFIG=$(CLUSTER_KUBECONFIG)`, which is your `KUBECONFIG` from before make started, or `~/.kube/config`. If your shell still exports the k3d kubeconfig, pass your own: `make cluster-up CONTEXT=x CLUSTER_KUBECONFIG=~/.kube/config`.

Other options: `DOMAIN_IP=<ip>` passes `--domain-ip`, `EKS=true` passes `--eks`.

## What it does

One `==>` line per step.

1. Pre-flight: tools, context, server version, default StorageClass, cluster-admin, and a node table (kernel, runtime, kubelet). If the control plane release exists it prints `already installed, upgrading`.
2. Prerequisites: Gateway API CRDs, cert-manager, External Secrets Operator, kgateway, OpenBao (dev mode, seeded with the default secrets), and a `ClusterSecretStore` named `default`.
3. TLS: a self-signed bootstrap issuer creates a CA, and the `openchoreo-ca` ClusterIssuer signs every gateway certificate with it.
4. Control plane, in two phases. The chart needs hostnames up front, but the hostnames come from the LoadBalancer IP, which only exists after the install. Phase 1 installs with placeholder hostnames to get the IP. Then the script creates the wildcard certificate, installs ThunderID with the real URLs, creates the Backstage ExternalSecret, and upgrades the control plane with the real hostnames and TLS. It waits for every deployment and for the cluster-gateway CA.
5. Default resources: labels the `default` namespace as a control plane namespace and applies the upstream `samples/getting-started/all.yaml`.
6. Data plane: installs it with TLS off, reads its LoadBalancer IP, creates its certificate, turns TLS on, and registers it as `ClusterDataPlane default`.
7. With `--with-build`: the workflow plane (Argo Workflows image `v4.0.15`, as the guide says), the build templates, and `ClusterWorkflowPlane default`.
8. With `--with-observability`: the observability plane, the logs, metrics and traces modules, the Kubernetes events collector, its own domain and certificate, and `ClusterObservabilityPlane default`. The data plane and workflow plane are linked to it.

At the end it writes `.cluster/<context>.env` (gitignored) and prints the console URL and the default login. Characters other than letters, digits, `.`, `_` and `-` in the context name become `_` in the file name, so an EKS ARN context still gives one flat file.

Re-running is safe. Every chart uses `helm upgrade --install`. The placeholder phase of each plane is skipped once its release is deployed, so a re-run does not switch TLS off or reset the hostnames.

## The env file

Plain `VAR=value` lines, for the tests and for your shell (`set -a; . .cluster/<ctx>.env; set +a`):

| Variable | Example |
|---|---|
| `CONTEXT` | `my-cluster` |
| `CP_BASE_DOMAIN` | `openchoreo.34-1-2-3.nip.io` |
| `DP_DOMAIN` | `apps.openchoreo.34-1-2-4.nip.io` |
| `CONSOLE_URL`, `API_URL`, `THUNDER_URL` | `https://console.<CP_BASE_DOMAIN>` and so on |
| `DP_GATEWAY_HOST_SUFFIX` | same as `DP_DOMAIN` |
| `DP_HTTPS_PORT` | `443` unless the data plane gateway uses another port |
| `WITH_BUILD`, `WITH_OBSERVABILITY` | `true` when that plane is registered in the cluster |
| `OBSERVER_URL` | only when observability is installed |

`WITH_BUILD` and `WITH_OBSERVABILITY` describe the cluster, not the last command line.

An app URL looks like `https://<env>-<namespace>.<DP_GATEWAY_HOST_SUFFIX>/<component>-<endpoint>/...`, with `:<DP_HTTPS_PORT>` after the host when the port is not 443. The guide does not show this pattern: it reads the host from the component's HTTPRoute. The pattern comes from the k3d tests in this kit (`development-default.openchoreoapis.localhost`). For a given app, the HTTPRoute is the source of truth:

```bash
kubectl --context <ctx> get httproute -A -l openchoreo.dev/component=<name> -o jsonpath='{.items[0].spec.hostnames[0]}'
```

## Domains

There is no DNS setup. Each plane gets a nip.io name built from its LoadBalancer IP, with dots turned into dashes:

- control plane: `openchoreo.<ip>.nip.io`, with `console.`, `api.` and `thunder.` in front
- data plane: `*.apps.openchoreo.<ip>.nip.io`
- observability plane: `observer.openchoreo.observability.<ip>.nip.io`

nip.io answers `<anything>.1-2-3-4.nip.io` with `1.2.3.4`.

When the LoadBalancer returns a hostname (AWS does), the script resolves it to its first IPv4 address. A cloud load balancer can have more than one IP, and they can change. The domain then points at one of them only. For anything longer-lived, use your own DNS name.

`--domain-ip` replaces the detected IP for every plane and skips the wait for a LoadBalancer address. Use it when clients reach all gateways through one address that is not the LoadBalancer IP, for example a NAT in front of the cluster. All three domains then point at the same IP.

`--eks` sets the annotation `service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing` on each gateway Service, as the guide shows for EKS. The guide only does this for the control and data plane. The script also does it for the observability plane; that part is not in the guide.

Not handled: a LoadBalancer that gives every Service the same IP (k3s servicelb, some MetalLB setups). The planes then need different gateway ports (the guide's "Single IP LoadBalancer" note). The script prints a warning when the control and data plane get the same IP, but does not change the ports.

Changing the domain later: ThunderID stores its OAuth apps and redirect URLs from its values file on the first install only. If the LoadBalancer IP changes, uninstall ThunderID, delete its PVC, and run the install again.

## TLS

All gateways use certificates from a self-signed CA. Browsers show a warning; accept it once per domain. The observer has its own domain, so accept that one too, or the console's logs and metrics views fail. Use `curl -k` for the same reason.

To move to a trusted CA: every Certificate refers to the ClusterIssuer `openchoreo-ca`. Replace that issuer (for example with a Let's Encrypt ACME ClusterIssuer that has the same name), then delete the `cp-gateway-tls`, `dp-gateway-tls` and `obs-gateway-tls` Secrets so cert-manager issues them again. Let's Encrypt wildcard certificates need a DNS-01 solver, and that needs a DNS zone you control, so this usually comes together with your own domain instead of nip.io. The install also sets `skip_tls_verify` on the API's JWKS call and `NODE_TLS_REJECT_UNAUTHORIZED=0` on Backstage; turn those off once the certificates are trusted.

## Not production-ready

This install is for trying OpenChoreo on real infrastructure. Do not put real users or data on it as is.

- OpenBao runs in dev mode: in memory, unsealed, root token `root`. Secrets are lost when the pod restarts. Production needs `server.dev.enabled=false`, storage and unsealing.
- The CA is self-signed, and several components skip TLS verification.
- The console users have published passwords: `admin@openchoreo.dev / Admin@123`, plus a developer, platform-engineer and sre user. The seeded secrets (Backstage, OpenSearch) are also published defaults. Anyone who can reach the console URL can log in.
- Built images go to ttl.sh: public, anonymous, deleted after 24 hours.
- Everything is in one cluster with no backups.

## `make cluster-platform`

Applies `platform/base/` with server-side apply and the field manager `starter-kit`, the same as `make platform`. Be aware: `platform/base/environments.yaml` points the `production` Environment at `ClusterDataPlane prod`, which exists only in the two-cluster k3d setup (`make up-prod`). On a live cluster with one data plane, deploys to production have no data plane until you register one named `prod` or change that reference.

## Cleanup

```bash
make cluster-down CONTEXT=my-cluster
```

This follows the guide's Cleanup section: it deletes the plane registrations, uninstalls the Helm releases, deletes the namespaces, and removes `.cluster/<context>.env`. It asks for confirmation unless you pass `YES=true` (script: `--yes`). Two additions to the guide: it also uninstalls the four observability module releases, and it uninstalls `kgateway-crds` from `openchoreo-control-plane`, where it was installed (the guide omits the namespace).

It leaves behind:

- CRDs: Gateway API, cert-manager, OpenChoreo, and whatever other charts keep on uninstall
- the ClusterIssuers `selfsigned-bootstrap` and `openchoreo-ca`
- the `openchoreo.dev/control-plane` label on the `default` namespace, and the sample resources in it
- namespaces OpenChoreo created for your workloads

Deleting the namespaces deletes the LoadBalancer Services, which releases the cloud load balancers. Check your cloud console afterwards anyway.

## Differences from the k3d installer

| Item | k3d (`scripts/install/install.sh`) | Live mode (guide) |
|---|---|---|
| kgateway | v2.3.1 | v2.3.11 |
| Backstage ExternalSecret | 5 keys, including GitHub ones | 3 keys |
| Workflow plane registry | in-cluster registry (twuni chart) | ttl.sh |
| Argo Workflows image | chart default | `v4.0.15` |
| Audit logs | on with observability | off |
| OpenSearch CPU request | from the profile | chart default |
| Metrics StatefulSet rollout wait | yes | no (the guide does not wait) |
| CoreDNS rewrite, machine-id fix | yes | not needed |

Both pin OpenChoreo charts 1.3.4, cert-manager v1.19.4, ESO 2.0.1, OpenBao 0.25.6, ThunderID 1.0.1, Gateway API v1.5.1, and the observability modules (logs 0.7.0, traces 0.8.0, metrics 0.8.0, events 0.1.2). The guide names the module versions only as constants. That they match the k3d pins is an assumption.
