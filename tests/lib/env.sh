#!/bin/bash
# tests/lib/env.sh - source me. Single place for every URL, host and client
# switch the acceptance tests use. No `set -e`, no `exit`: the caller stays in control.
#
# STARTER_KIT_MODE=local (default): k3d, http on *.localhost. Values below are the
#   defaults the tests always used; env vars still override them.
# STARTER_KIT_MODE=cluster CONTEXT=<ctx>: live cluster. Sources .cluster/<ctx>.env
#   (written by scripts/cluster/install.sh), https with a self-signed CA, curl -k,
#   and kubectl pinned to the context.
#
# Variables : CONSOLE_URL API_URL THUNDER_URL OBSERVER_URL CONSOLE_REDIRECT
#             ADMIN_USER ADMIN_PASS REGISTRY_HOST DP_DOMAIN DP_PORT APP_SCHEME
# Helpers   : kc <args>               kubectl, pinned to $CONTEXT in cluster mode
#             app_origin <host> [port] scheme://host[:port] of a data-plane host
#             app_url <env> <ns>       origin of the gateway host <env>-<ns>.$DP_DOMAIN
#             curl                     cluster mode only: adds -k; with
#                                      IN_CLUSTER_CURL=1 runs inside the toolbox pod
#                                      (SMOKE_NS/SMOKE_POD), so tests need no change.

STARTER_KIT_MODE=${STARTER_KIT_MODE:-local}
_env_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
STARTER_KIT_ROOT=$_env_root

if [ "$STARTER_KIT_MODE" = cluster ]; then
  [ -n "${CONTEXT:-}" ] || { echo "env.sh: CONTEXT is required when STARTER_KIT_MODE=cluster" >&2; return 1; }
  _env_file="$_env_root/.cluster/${CONTEXT//[^A-Za-z0-9._-]/_}.env"
  [ -f "$_env_file" ] || { echo "env.sh: $_env_file not found (run scripts/cluster/install.sh)" >&2; return 1; }
  # shellcheck source=/dev/null
  . "$_env_file"
  : "${CP_BASE_DOMAIN:?env.sh: CP_BASE_DOMAIN missing in $_env_file}"
  : "${DP_DOMAIN:?env.sh: DP_DOMAIN missing in $_env_file}"
  CONSOLE_URL=${CONSOLE_URL:-https://console.$CP_BASE_DOMAIN}
  API_URL=${API_URL:-https://api.$CP_BASE_DOMAIN}
  THUNDER_URL=${THUNDER_URL:-https://thunder.$CP_BASE_DOMAIN}
  OBSERVER_URL=${OBSERVER_URL:-https://observer.$CP_BASE_DOMAIN}
  APP_SCHEME=https
  DP_PORT=
  kc() { kubectl --context "$CONTEXT" "$@"; }

  # Plain `kubectl` (tests, scripts/*.sh, children) follows the context through a
  # single-context kubeconfig; created once per run, smoke.sh removes it.
  if [ -z "${STARTER_KIT_KUBECONFIG:-}" ]; then
    STARTER_KIT_KUBECONFIG=${TMPDIR:-/tmp}/starter-kit-$CONTEXT.kubeconfig
    (umask 077; kubectl config view --raw --minify --context "$CONTEXT" >"$STARTER_KIT_KUBECONFIG") \
      || { echo "env.sh: context $CONTEXT not found in kubeconfig" >&2; return 1; }
  fi
  export STARTER_KIT_KUBECONFIG KUBECONFIG="$STARTER_KIT_KUBECONFIG"

  SMOKE_NS=${SMOKE_NS:-starter-kit-smoke}
  SMOKE_POD=${SMOKE_POD:-curl-toolbox}

  # Run curl inside the toolbox pod. -o/-c files and -b jars are copied through
  # exec, mapped to a pod path derived from the local path.
  _curl_pod() {
    local a prev="" args=() pulls=() p
    for a in "$@"; do
      case "$prev" in
        -o|-c|-b)
          if [ "$a" != /dev/null ] && [ "$a" != - ] && { [ "$prev" != -b ] || [ -f "$a" ]; }; then
            p=/tmp/curl-$(printf %s "$a" | cksum | cut -d' ' -f1)
            [ "$prev" = -b ] && kc exec -i -n "$SMOKE_NS" "$SMOKE_POD" -- sh -c "cat >$p" <"$a"
            [ "$prev" != -b ] && pulls+=("$a:$p")
            prev=$a; args+=("$p"); continue
          fi ;;
      esac
      prev=$a; args+=("$a")
    done
    local rc=0
    kc exec -n "$SMOKE_NS" "$SMOKE_POD" -- curl -k "${args[@]}" || rc=$?
    for a in ${pulls[@]+"${pulls[@]}"}; do
      kc exec -n "$SMOKE_NS" "$SMOKE_POD" -- sh -c "cat '${a#*:}' 2>/dev/null; rm -f '${a#*:}'" >"${a%%:*}" || true
    done
    return "$rc"
  }
  curl() {
    if [ "${IN_CLUSTER_CURL:-0}" = 1 ]; then _curl_pod "$@"; else command curl -k "$@"; fi
  }
  # Scripts the tests call (scripts/*.sh) are bash too: hand them the same curl and kc.
  export -f kc _curl_pod curl
  export CONTEXT SMOKE_NS SMOKE_POD IN_CLUSTER_CURL
else
  CONSOLE_URL=${CONSOLE_URL:-http://openchoreo.localhost:8080}
  API_URL=${API_URL:-http://api.openchoreo.localhost:8080}
  THUNDER_URL=${THUNDER_URL:-http://thunder.openchoreo.localhost:8080}
  OBSERVER_URL=${OBSERVER_URL:-http://observer.openchoreo.localhost:11080}
  DP_DOMAIN=${DP_DOMAIN:-openchoreoapis.localhost}
  DP_PORT=${DP_PORT:-19080}
  APP_SCHEME=http
  kc() { kubectl "$@"; }
fi

CONSOLE_REDIRECT=${CONSOLE_REDIRECT:-$CONSOLE_URL/api/auth/openchoreo-auth/handler/frame}
ADMIN_USER=${ADMIN_USER:-admin@openchoreo.dev}
ADMIN_PASS=${ADMIN_PASS:-Admin@123}
# Image registry the build add-on pushes to (tests 07, 08).
# Live cluster mode pushes built images to ttl.sh (see scripts/cluster/install.sh).
if [ "$STARTER_KIT_MODE" = cluster ]; then REGISTRY_HOST=${REGISTRY_HOST:-ttl.sh}; fi
REGISTRY_HOST=${REGISTRY_HOST:-host.k3d.internal:10082}

# app_origin <host> [port]: the port only applies where DP_PORT is set (local).
app_origin() { echo "$APP_SCHEME://$1${DP_PORT:+:${2:-$DP_PORT}}"; }
# app_url <env> <ns>: gateway origin of the project namespace, e.g. development-default.
app_url() { app_origin "$1-$2.$DP_DOMAIN"; }

unset _env_root _env_file

# platform_manifests: what make platform / make cluster-platform applies (see the script).
platform_manifests() { bash "$STARTER_KIT_ROOT/scripts/platform-manifests.sh"; }
