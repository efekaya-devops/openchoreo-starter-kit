# First look

`make demo` installs the control plane and the data plane. No build plane. No observability plane. The profile is `profiles/demo.env`.

## What `scripts/preflight.sh` checks

- Required tools: docker, k3d, kubectl, helm, curl, jq
- Docker is reachable
- VM memory: 4 GiB for the demo, 10 GiB for the full profile
- Free ports: 8080, 19080, 19081, and 11080 (for the full profile)
- Whether the cluster already exists

## What `scripts/demo.sh` does

1. Deploys the sample service `hello` (`platform/samples/hello`).
2. Waits for Ready.
3. Finds the route.
4. Calls it and expects HTTP 200.
5. Prints URLs and next steps.

## Try next

- Open the component in the console.
- Promote hello to staging and production. See [multi-cluster-promotion.md](multi-cluster-promotion.md).
- Create a service from a golden path. See [golden-paths.md](golden-paths.md).

## Switch to the full install

```
make down
make up
make platform
make acceptance
```
