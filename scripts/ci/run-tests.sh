#!/usr/bin/env bash
# CI only: runs acceptance tests one by one against the running cluster and keeps going
# after a failure, so one run shows every broken test. Prints a table and a count.
# Usage: scripts/ci/run-tests.sh [test-file ...]   (default: all of tests/acceptance, in order)
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-openchoreo.yaml}"
if [ $# -gt 0 ]; then tests=("$@"); else tests=(tests/acceptance/*.sh); fi

pass=0 skip=0 fail=0 rows="" start=$SECONDS
for t in "${tests[@]}"; do
  t=tests/acceptance/$(basename "$t")
  echo "::group::$t"
  t0=$SECONDS
  out=$(timeout 1500 bash "$t" 2>&1); rc=$?
  echo "$out"
  echo "::endgroup::"
  s=$((SECONDS - t0))
  if [ "$rc" -ne 0 ]; then res=FAIL; fail=$((fail + 1)); echo "::error::$t failed after ${s}s"
  elif grep -q '^\[PASS\].*skipped' <<<"$out"; then res=SKIP; skip=$((skip + 1))
  else res=PASS; pass=$((pass + 1)); fi
  rows+=$(printf '%-5s %4ss  %s' "$res" "$s" "$(basename "$t")")$'\n'
done

summary="$pass passed, $skip skipped, $fail failed of ${#tests[@]} tests in $((SECONDS - start))s ($(uname -m))"
printf '\n%s%s\n' "$rows" "$summary"
[ -z "${GITHUB_STEP_SUMMARY:-}" ] || printf '```\n%s%s\n```\n' "$rows" "$summary" >> "$GITHUB_STEP_SUMMARY"
[ "$fail" -eq 0 ]
