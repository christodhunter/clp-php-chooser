#!/usr/bin/env bash
# M2: `switch --dry-run` and the web "plan" do not touch the live system at all.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/security-lib.sh"
trap 'kill_sleepers; rm -f "$HELPER_CONF"; rmuser m2_admin' EXIT
rm -f "$HELPER_CONF"
snap() { # recursive listing + hashes of everything a plan must not change
  {
    echo "## /etc/apt"; find /etc/apt -printf '%p %y %m %u:%g %s %T@\n' | sort
    echo "## /etc/apt hashes"; find /etc/apt -type f -exec sha256sum {} + | sort -k2
    echo "## lists (names)"; ls -R /var/lib/apt/lists | sort
    echo "## dpkg status"; sha256sum /var/lib/dpkg/status
    echo "## dpkg -l"; dpkg -l | md5sum
    echo "## keyrings"; ls -la /usr/share/keyrings /etc/apt/keyrings 2>&1
    echo "## trusted.gpg.d"; ls -la /etc/apt/trusted.gpg.d | sort
  }
}
BEFORE=$(snap)
tmpleft() { ls -d /tmp/clp-phpctl-plan.* /tmp/clp-phpctl-key.* /tmp/clp-phpctl-gnupg.* 2>/dev/null | wc -l; }
check "no leftover temp dirs at start" 0 "$(tmpleft)"

out=$("$CLP" switch 8.3 sury --dry-run 2>&1); rc=$?
check "dry-run sury exit code" 0 "$rc"
checkg "dry-run output has the mapping" '*Extension mapping*' "$out"
check "live system identical after dry-run sury" "$BEFORE" "$(snap)"
check "no temp dirs left" 0 "$(tmpleft)"
check "no pin" absent "$(file_state "$PINF")"

out=$("$CLP" switch 8.3 sury --dry-run --json 2>&1); check "dry-run --json valid and ok" "True True" "$(echo "$out" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["ok"], d["dry_run"])')"
check "live system identical after --json dry-run" "$BEFORE" "$(snap)"

"$CLP" switch 8.3 distro --dry-run >/dev/null 2>&1; echo "    (distro dry-run exit $?)"
check "live system identical after dry-run distro" "$BEFORE" "$(snap)"

echo "# --- SIGTERM during a plan leaves nothing behind"
start_paused plan_env "$CLP" switch 8.3 sury --dry-run; check "plan paused" 0 "$?"
check "temp dir exists while planning" 1 "$([ "$(tmpleft)" -ge 1 ] && echo 1 || echo 0)"
check "temp dir mode 700" 700 "$(stat -c %a "$(ls -d /tmp/clp-phpctl-plan.* | head -1)")"
kill -TERM "$CLI_PID"; wait "$CLI_PID"; check "SIGTERM exit code" 143 "$?"
kill_sleepers
check "temp dir removed by the trap" 0 "$(tmpleft)"
check "live system identical after interrupted plan" "$BEFORE" "$(snap)"

echo "# --- the web API plan call (admin session through nginx)"
rmuser m2_admin; mkuser m2_admin admin >/dev/null; login m2_admin >/dev/null
J=/tmp/cj_m2_admin
TOK=$(curl -sk -b $J "$PANEL/phpctl/api/csrf" | jsonget data.token)
BEFORE=$(snap)
R=$(curl -sk -b $J -X POST -H "Origin: $PANEL" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK" -d '{"version":"8.3","source":"sury"}' "$PANEL/phpctl/api/plan")
check "web plan ok" "True True" "$(echo "$R" | jsonget data.ok) $(echo "$R" | jsonget data.dry_run)"
check "live system identical after the web plan" "$BEFORE" "$(snap)"
R=$(curl -sk -b $J -X POST -H "Origin: $PANEL" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK" -d '{"version":"8.3","source":"distro"}' "$PANEL/phpctl/api/plan")
check "live system identical after the web plan (distro)" "$BEFORE" "$(snap)"
check "dpkg --audit clean" "" "$(dpkg --audit)"
grep -q 'Nothing has changed yet' /workspace/src/web/static/app.js && echo "    (UI text 'Nothing has changed yet' is present and now literally true)"
check "UI text kept" 1 "$(grep -c 'Nothing has changed yet' /workspace/src/web/static/app.js)"
check "dry-run help says the live system is untouched" 1 "$("$CLP" switch --help | grep -c 'private apt environment')"
summary
