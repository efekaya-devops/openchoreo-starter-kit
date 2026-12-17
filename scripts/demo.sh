#!/usr/bin/env bash
# First look after `make up PROFILE=demo` and `make platform`: deploys the hello
# sample, waits until it answers, and prints where to look next. Idempotent.
set -euo pipefail
cd "$(dirname "$0")/.."
# Always the kit's own kubeconfig, never your default context.
export KUBECONFIG="$HOME/.kube/k3d-openchoreo.yaml"

echo "==> Deploying the sample service hello"
kubectl apply -f platform/samples/hello/component.yaml >/dev/null
kubectl apply -f platform/samples/hello/workload.yaml >/dev/null

echo "==> Waiting for hello to be Ready in development (up to 3 minutes)"
deadline=$((SECONDS + 180))
until [ "$(kubectl get releasebinding hello-development -n default \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; do
  [ "$SECONDS" -lt "$deadline" ] || { echo "hello is not Ready after 3 minutes: kubectl get releasebinding -n default"; exit 1; }
  sleep 5
done

route_ns=""
until [ -n "$route_ns" ]; do
  route_ns=$(kubectl get httproute -A -l openchoreo.dev/component=hello \
    -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)
  [ "$SECONDS" -lt "$deadline" ] || { echo "no route for hello yet: kubectl get httproute -A"; exit 1; }
  [ -n "$route_ns" ] || sleep 5
done
host=$(kubectl get httproute -n "$route_ns" -o jsonpath='{.items[0].spec.hostnames[0]}')
path=$(kubectl get httproute -n "$route_ns" -o jsonpath='{.items[0].spec.rules[0].matches[0].path.value}')
url="http://${host}:19080${path}/greeter/greet"
code=$(curl -s -o /dev/null -w '%{http_code}' --retry 5 --retry-delay 2 "$url" || true)

cat <<MSG

OpenChoreo is running.

  Console   http://openchoreo.localhost:8080
  Login     admin@openchoreo.dev / Admin@123   (upstream dev default, local only)
  hello     $url   (HTTP $code)

Try next:
  - In the console, open the project "default" and the component "hello".
  - Promote hello to staging and production: docs/learn/multi-cluster-promotion.md
  - Create your own service from a golden path: docs/learn/golden-paths.md
  - Run the full acceptance suite: make down, then make up, make platform, make acceptance

Remove everything: make down
MSG
