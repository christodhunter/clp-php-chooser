#!/usr/bin/env bash
# H1: crash safety. Traps roll back on SIGTERM, a SIGKILL leaves a journal that `recover` finishes,
# the helper recovers before starting a job, RuntimeMaxSec and the plan timeout stop hung jobs cleanly.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/security-lib.sh"
trap 'kill_sleepers; rm -f "$HELPER_CONF"' EXIT
rm -f "$HELPER_CONF"
BUILD=$(pkgv83); SET0=$(pkgset83); LIST0=$(file_state "$SURYLIST")
assert_clean83 "baseline" "$BUILD"

echo "# --- SIGTERM mid-switch: trap rolls back"
start_paused pin_written "$CLP" switch 8.3 sury --yes; check "paused after the pin was written" 0 "$?"
check "pin is live while paused" present "$(file_state "$PINF" | cut -d: -f1)"
check "journal exists while paused" present "$(file_state "$ST/8.3/pending.json" | cut -d: -f1)"
check "journal mode 600" 600 "$(stat -c %a "$ST/8.3/pending.json")"
checkg "journal phase is pin" '*"phase": "pin"*' "$(cat "$ST/8.3/pending.json")"
kill -TERM "$CLI_PID"; wait "$CLI_PID"; check "SIGTERM exit code" 143 "$?"
assert_clean83 "after SIGTERM at pin_written" "$BUILD"
check "sury list back to its previous state" "$LIST0" "$(file_state "$SURYLIST")"
check "package set unchanged" "$SET0" "$(pkgset83)"
checkg "trap announced the rollback" '*rolled back*' "$(cat /tmp/sec-cli.out)"
kill_sleepers

echo "# --- SIGTERM after the packages were installed: rollback restores the CloudPanel build"
start_paused installed "$CLP" switch 8.3 sury --yes; check "paused after install" 0 "$?"
checkg "packages are Sury's while paused" '*debsuryorg*' "$(pkgv83)"
kill -TERM "$CLI_PID"; kill -TERM "$CLI_PID" 2>/dev/null; wait "$CLI_PID"; check "SIGTERM (twice) exit code" 143 "$?"
assert_clean83 "after SIGTERM at installed" "$BUILD"
check "package set restored" "$SET0" "$(pkgset83)"
check "rollback ran once despite two signals" 1 "$(grep -c 'rolled back' /tmp/sec-cli.out)"
checkg "site works on the CloudPanel build" '*PHPVER=8.3*EXTENSIONS=57*' "$(site83)"
check "doctor has no FAIL" 1 "$("$CLP" doctor >/dev/null 2>&1; [ $? -lt 2 ] && echo 1 || echo 0)"
kill_sleepers

echo "# --- SIGINT and SIGHUP behave the same"
start_paused pin_written "$CLP" switch 8.3 sury --yes; kill -INT "$CLI_PID"; wait "$CLI_PID"; check "SIGINT exit code" 130 "$?"; assert_clean83 "after SIGINT" "$BUILD"; kill_sleepers
start_paused pin_written "$CLP" switch 8.3 sury --yes; kill -HUP "$CLI_PID"; wait "$CLI_PID"; check "SIGHUP exit code" 129 "$?"; assert_clean83 "after SIGHUP" "$BUILD"; kill_sleepers

echo "# --- SIGKILL after the pin was written: marker remains, doctor FAIL, recover restores"
start_paused pin_written "$CLP" switch 8.3 sury --yes; check "paused" 0 "$?"
kill -KILL "$CLI_PID"; wait "$CLI_PID" 2>/dev/null; kill_sleepers
check "pin left behind by the killed process" present "$(file_state "$PINF" | cut -d: -f1)"
check "journal remains" present "$(file_state "$ST/8.3/pending.json" | cut -d: -f1)"
out=$("$CLP" doctor 2>&1); rc=$?
check "doctor exit code FAIL" 2 "$rc"; checkg "doctor says interrupted switch for 8.3" '*FAIL*interrupted switch for 8.3*' "$out"
out=$("$CLP" switch 8.3 cloudpanel --dry-run 2>&1); check "dry-run refuses while a journal exists" 2 "$?"
out=$("$CLP" recover 2>&1); check "recover exit code" 0 "$?"
assert_clean83 "after recover (pin_written)" "$BUILD"
check "sury list restored" "$LIST0" "$(file_state "$SURYLIST")"
check "doctor has no FAIL after recover" 1 "$("$CLP" doctor >/dev/null 2>&1; [ $? -lt 2 ] && echo 1 || echo 0)"
check "recover with nothing pending" 0 "$("$CLP" recover >/dev/null 2>&1; echo $?)"

echo "# --- SIGKILL after install: packages are Sury's, recover brings back the exact CloudPanel build"
start_paused installed "$CLP" switch 8.3 sury --yes; check "paused after install" 0 "$?"
kill -KILL "$CLI_PID"; wait "$CLI_PID" 2>/dev/null; kill_sleepers
checkg "packages are Sury's after the kill" '*debsuryorg*' "$(pkgv83)"
check "journal remains" present "$(file_state "$ST/8.3/pending.json" | cut -d: -f1)"
check "doctor FAIL" 2 "$("$CLP" doctor >/dev/null 2>&1; echo $?)"
out=$("$CLP" recover 2>&1); check "recover exit code" 0 "$?"
assert_clean83 "after recover (installed)" "$BUILD"
check "package set restored" "$SET0" "$(pkgset83)"
checkg "site works again" '*PHPVER=8.3*EXTENSIONS=57*' "$(site83)"
check "doctor has no FAIL" 1 "$("$CLP" doctor >/dev/null 2>&1; [ $? -lt 2 ] && echo 1 || echo 0)"

echo "# --- a switch/rollback recovers an earlier interrupted run first"
start_paused installed "$CLP" switch 8.3 sury --yes; kill -KILL "$CLI_PID"; wait "$CLI_PID" 2>/dev/null; kill_sleepers
out=$("$CLP" switch 8.3 cloudpanel --yes 2>&1); check "switch recovered first, then was a no-op" 0 "$?"
checkg "output mentions the recovery" '*recovering interrupted switch*' "$out"
assert_clean83 "after switch-triggered recovery" "$BUILD"

echo "# --- helper: recovers before starting a job, refuses when recovery fails"
start_paused installed "$CLP" switch 8.3 sury --yes; kill -KILL "$CLI_PID"; wait "$CLI_PID" 2>/dev/null; kill_sleepers
r=$(helper_call '{"action":"switch","args":{"version":"8.3","source":"cloudpanel"}}')
check "helper accepted the job after a successful recover" True "$(echo "$r" | jsonget ok)"
JOB=$(echo "$r" | jsonget data.job)
for i in $(seq 1 60); do st=$(helper_call "{\"action\":\"job\",\"args\":{\"id\":\"$JOB\"}}" | jsonget data.status); [ "$st" != running ] && break; sleep 1; done
check "job finished ok (no-op switch)" ok "$st"
assert_clean83 "after helper-triggered recovery" "$BUILD"
# a journal that cannot be recovered: bogus state_dir
mkdir -p "$ST/8.3"; cat >"$ST/8.3/pending.json" <<J
{
  "version": "8.3",
  "kind": "switch",
  "target": "sury",
  "state_dir": "/nonexistent/bogus",
  "phase": "install",
  "pin_existed": "0",
  "list_existed": "0",
  "list_touched": "0",
  "started": "x"
}
J
chmod 600 "$ST/8.3/pending.json"
njobs=$(ls "$ST/jobs" | wc -l)
r=$(helper_call '{"action":"switch","args":{"version":"8.3","source":"cloudpanel"}}')
check "helper refuses to start a job" recovery_failed "$(echo "$r" | jsonget error)"
check "no job was created" "$njobs" "$(ls "$ST/jobs" | wc -l)"
"$CLP" switch 8.3 sury --yes >/dev/null 2>&1; check "CLI switch refuses (exit 6)" 6 "$?"
"$CLP" rollback 8.3 >/dev/null 2>&1; check "CLI rollback refuses (exit 6)" 6 "$?"
check "doctor FAIL while it cannot be recovered" 2 "$("$CLP" doctor >/dev/null 2>&1; echo $?)"
check "no pin created by the refused switch" absent "$(file_state "$PINF")"
rm -f "$ST/8.3/pending.json"
assert_clean83 "after removing the bogus journal" "$BUILD"

echo "# --- RuntimeMaxSec stops a hung job cleanly (rollback through the trap)"
mkdir -p /etc/clp-phpctl; printf 'job_runtime_max_sec=100\njob_stop_timeout_sec=120\ntest_pause_after=pin_written\n' >"$HELPER_CONF"; chmod 640 "$HELPER_CONF"
rm -f "$ST/test-paused-pin_written"
r=$(helper_call '{"action":"switch","args":{"version":"8.3","source":"sury"}}'); JOB=$(echo "$r" | jsonget data.job)
check "job started" 1 "$(echo "$JOB" | grep -cE '^[0-9a-f]{32}$')"
for i in $(seq 1 90); do [ -f "$ST/test-paused-pin_written" ] && break; sleep 1; done
check "job reached the pause" yes "$([ -f "$ST/test-paused-pin_written" ] && echo yes || echo no)"
check "pin is live while the job hangs" present "$(file_state "$PINF" | cut -d: -f1)"
for i in $(seq 1 120); do st=$(helper_call "{\"action\":\"job\",\"args\":{\"id\":\"$JOB\"}}" | jsonget data.status); [ "$st" != running ] && break; sleep 2; done
check "job ended as failed (killed by RuntimeMaxSec)" failed "$st"
assert_clean83 "after RuntimeMaxSec" "$BUILD"
check "job unit is gone" inactive "$(systemctl is-active "clp-phpctl-job-$JOB.service" 2>/dev/null || true)"
check "no stray sleeper or CLI" 0 "$(pgrep -fc 'sleep 3600|clp-phpctl switch' || true)"
kill_sleepers

echo "# --- helper plan timeout kills the whole process group and leaves nothing"
printf 'plan_timeout_sec=5\ntest_pause_after=plan_env\n' >"$HELPER_CONF"
t0=$(date +%s)
r=$(helper_call '{"action":"plan","args":{"version":"8.3","source":"sury"}}')
t1=$(date +%s)
check "plan answered with timeout" timeout "$(echo "$r" | jsonget error)"
check "plan returned within 60 s" 1 "$([ $((t1-t0)) -lt 60 ] && echo 1 || echo 0)"
sleep 2
check "no CLI or sleeper left running" 0 "$(pgrep -fc 'sleep 3600|clp-phpctl switch' || true)"
assert_clean83 "after plan timeout" "$BUILD"
check "doctor has no FAIL" 1 "$("$CLP" doctor >/dev/null 2>&1; [ $? -lt 2 ] && echo 1 || echo 0)"
rm -f "$HELPER_CONF"
kill_sleepers
summary
