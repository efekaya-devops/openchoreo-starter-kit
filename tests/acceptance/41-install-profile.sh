#!/bin/bash
# Install options come from profiles/*.env. Static: only `make -n`,
# never a real `make up` with another profile (it would create a second cluster).
set -euo pipefail
cd "$(dirname "$0")/../.."

# One final line per run: [PASS] <what> or [FAIL] <what>.
# A test another test invokes runs with ACC_CHILD=1 and stays silent on
# success - the caller prints its own line. Failure always prints [FAIL].
# cleanup(), if defined, runs first; its status never masks the test's.
WHAT="install options come from the profile; a missing profile fails"
acc_finish() {
  local rc="$1"
  if [ "$rc" -eq 0 ]; then
    [ "${ACC_CHILD:-0}" = "1" ] || echo "[PASS] $WHAT"
  else
    echo "[FAIL] $WHAT"
  fi
  exit "$rc"
}
trap 'rc=$?; cleanup 2>/dev/null || true; acc_finish "$rc"' EXIT

out=$(make -n up PROFILE=local)
grep -q -- '--version 1.3.4 --with-build --with-observability' <<<"$out" \
  || { echo "local: flags missing from: $out"; exit 1; }

out=$(make -n up PROFILE=example-small)
grep -q 'openchoreo-small' <<<"$out" || { echo "example-small: cluster name missing"; exit 1; }
! grep -q -- '--with-observability' <<<"$out" || { echo "example-small: unexpected --with-observability"; exit 1; }

if make -n up PROFILE=nope >/dev/null 2>&1; then echo "missing profile did not fail"; exit 1; fi

n=$(grep -c '1\.3\.4' Makefile || true)
[ "$n" = 0 ] || { echo "Makefile hardcodes the version ($n lines)"; exit 1; }
echo "ok: flags come from the profile, missing profile fails, no version in Makefile"
