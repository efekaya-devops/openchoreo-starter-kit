#!/bin/bash
# Run the acceptance subset in tests/cluster-smoke.list (and, with --addons, the installed
# add-ons from tests/cluster-addons.list) against a live cluster. Stops at the first failure.
#   scripts/cluster/smoke.sh --context <ctx> [--addons] [--in-cluster-curl]
# --in-cluster-curl: the host cannot reach the LoadBalancer (k3d emulating a cluster). HTTP
# calls of the tests go through `kubectl exec` into one curl pod in namespace starter-kit-smoke
# (see tests/lib/env.sh); the pod is removed at the end.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1

usage() { echo "usage: $0 --context <ctx> [--addons] [--in-cluster-curl]" >&2; exit 2; }
ctx="" addons=0 incluster=0
while [ $# -gt 0 ]; do
  case "$1" in
    --context) ctx=${2:-}; shift 2 || usage ;;
    --addons) addons=1; shift ;;
    --in-cluster-curl) incluster=1; shift ;;
    *) usage ;;
  esac
done
[ -n "$ctx" ] || usage

export STARTER_KIT_MODE=cluster CONTEXT=$ctx
[ "$incluster" = 1 ] && export IN_CLUSTER_CURL=1
unset STARTER_KIT_KUBECONFIG
# shellcheck source=../../tests/lib/env.sh
. tests/lib/env.sh || exit 1
kc get ns >/dev/null 2>&1 || { echo "smoke: context $ctx is not reachable" >&2; exit 1; }

made_ns=0
cleanup() {
  if [ "$incluster" = 1 ]; then
    kc delete pod "$SMOKE_POD" -n "$SMOKE_NS" --ignore-not-found --now >/dev/null 2>&1
    [ "$made_ns" = 1 ] && kc delete ns "$SMOKE_NS" --ignore-not-found >/dev/null 2>&1
  fi
  rm -f "$STARTER_KIT_KUBECONFIG"
}
trap cleanup EXIT

if [ "$incluster" = 1 ]; then
  # A namespace left terminating by an earlier run cannot take new pods; wait it out.
  if [ "$(kc get ns "$SMOKE_NS" -o jsonpath='{.status.phase}' 2>/dev/null)" = Terminating ]; then
    kc wait --for=delete "ns/$SMOKE_NS" --timeout=180s >/dev/null 2>&1 || true
  fi
  if ! kc get ns "$SMOKE_NS" >/dev/null 2>&1; then
    kc create ns "$SMOKE_NS" >/dev/null || exit 1
    made_ns=1
  fi
  kc delete pod "$SMOKE_POD" -n "$SMOKE_NS" --ignore-not-found --now >/dev/null 2>&1
  kc run "$SMOKE_POD" -n "$SMOKE_NS" --image=curlimages/curl:8.11.1 --restart=Never \
    --command -- sleep 7200 >/dev/null || exit 1
  kc wait -n "$SMOKE_NS" "pod/$SMOKE_POD" --for=condition=Ready --timeout=120s >/dev/null \
    || { echo "smoke: curl toolbox pod did not become Ready" >&2; exit 1; }
fi

# <file> lines of the smoke list, then the add-on lines whose add-ons are installed.
plan=$(grep -vE '^\s*(#|$)' tests/cluster-smoke.list)
skipped=""
if [ "$addons" = 1 ]; then
  while read -r f need; do
    ok=1
    case ",$need," in *,build,*) [ "${WITH_BUILD:-}" = true ] || ok=0 ;; esac
    case ",$need," in *,observability,*) [ "${WITH_OBSERVABILITY:-}" = true ] || ok=0 ;; esac
    if [ "$ok" = 1 ]; then plan+=$'\n'$f; else skipped+="$f ($need not installed)"$'\n'; fi
  done < <(grep -vE '^\s*(#|$)' tests/cluster-addons.list)
fi

pass=0 total=0
start=$SECONDS
for t in $plan; do
  total=$((total + 1))
  echo "== $t"
  if bash "tests/acceptance/$t"; then
    pass=$((pass + 1))
  else
    echo "== FAILED: $t"
    break
  fi
done

echo "== summary: $pass/$(echo "$plan" | wc -l | tr -d ' ') passed in $((SECONDS - start))s (context $ctx)"
[ -z "$skipped" ] || printf 'skipped add-on tests:\n%s' "$skipped"
[ "$pass" = "$total" ] && [ "$total" -gt 0 ]
