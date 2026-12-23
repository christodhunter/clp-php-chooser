#!/usr/bin/env bash
# Runs every suite inside the clp-test container (as root) from a restored clean baseline with the CLI and the web
# add-on installed:   docker exec clp-test bash /workspace/tests/run-all.sh
# Prints one line per suite (passed/failed) and exits non-zero when any suite fails. Takes ~25 minutes.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SUITES=(unit.sh integration.sh web-unit.sh web-install.sh web-auth.sh web-api.sh
        patcher-unit.sh patcher-sandbox.sh patcher-install.sh patcher-update.sh patcher-fail.sh patcher-uninstall.sh patcher-real-update.sh
        security-h1.sh security-m1.sh security-m2.sh security-m3.sh security-m4.sh
        security-m5.sh security-li.sh prune.sh builtin-ext.sh status-perf.sh
        release.sh)   # last: uninstalls and reinstalls the add-on from a release tarball
. "$here/testmode.sh"; testmode_on; trap 'testmode_off' EXIT    # test hooks are inert without this marker (L8)
LOGDIR=${RUNALL_LOGDIR:-/tmp/run-all.$$}; mkdir -p "$LOGDIR"
ROWS=(); TP=0; TF=0; BAD=0
reset83() { # integration leaves 8.3 on Sury on purpose; later suites expect the CloudPanel build
  local s; s=$(clp-phpctl status --json | python3 -c 'import json,sys
for v in json.load(sys.stdin)["versions"]:
    if v["version"]=="8.3": print(v["source"])')
  # undo the final switch with the saved state, so no unrolled-back state is left for later "nothing to roll back" checks
  [ "$s" = cloudpanel ] || clp-phpctl rollback 8.3 >/dev/null 2>&1 || clp-phpctl switch 8.3 cloudpanel --yes >/dev/null 2>&1
}
for s in "${SUITES[@]}"; do
  printf '\n################ tests/%s  (%s)\n' "$s" "$(date +%T)"
  bash "$here/$s" 2>&1 | tee "$LOGDIR/$s.log"
  rc=${PIPESTATUS[0]}
  p=$(grep -Eo 'passed=[0-9]+' "$LOGDIR/$s.log" | tail -1 | cut -d= -f2)
  f=$(grep -Eo 'failed=[0-9]+' "$LOGDIR/$s.log" | tail -1 | cut -d= -f2)
  if [ -z "$p" ]; then # unit.sh prints "unit: N passed, M failed"
    p=$(sed -n 's/^unit: \([0-9]*\) passed, \([0-9]*\) failed.*/\1/p' "$LOGDIR/$s.log" | tail -1)
    f=$(sed -n 's/^unit: \([0-9]*\) passed, \([0-9]*\) failed.*/\2/p' "$LOGDIR/$s.log" | tail -1)
  fi
  p=${p:-0}; f=${f:-0}
  TP=$((TP+p)); TF=$((TF+f))
  st=PASS; if [ "$rc" -ne 0 ] || [ "$f" -ne 0 ]; then st=FAIL; BAD=$((BAD+1)); fi
  ROWS+=("$(printf '%-4s %-26s passed=%-4s failed=%-3s exit=%s' "$st" "$s" "$p" "$f" "$rc")")
  [ "$s" = integration.sh ] && reset83
done
printf '\n================ run-all summary ================\n'
printf '%s\n' "${ROWS[@]}"
printf 'TOTAL passed=%s failed=%s suites_failed=%s\n' "$TP" "$TF" "$BAD"
[ "$BAD" -eq 0 ]
