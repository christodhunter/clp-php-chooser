#!/usr/bin/env bash
# L1-L11 and I1-I3 of the security review (2026-12-21) plus the free-space check before saving a state.
# Run in the clp-test container as root with the CLI and the web add-on installed (from the clean baseline).
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/patcher-lib.sh"
. "$HERE/security-lib.sh"
SRC=/workspace/src
S=$(mktemp -d /tmp/li-test.XXXXXX); chmod 755 "$S"
MK=/etc/clp-phpctl/test-mode
VICTIM=/root/l1-victim
LOGF=/var/log/clp-phpctl-patcher.log
CONF=/etc/clp-phpctl/clp-phpctl.conf
cp -p "$MK" "$S/marker.bak"
[ -f "$CONF" ] && cp -p "$CONF" "$S/conf.bak"
restore_all() {
  kill_sleepers
  pkill -f "$S/plant.py" 2>/dev/null; pkill -f "$S/poll.py" 2>/dev/null
  rm -f "$MK"; cp -p "$S/marker.bak" "$MK"
  if [ -f "$S/conf.bak" ]; then cp -p "$S/conf.bak" "$CONF"; else rm -f "$CONF"; fi
  rm -f "$VICTIM" "$HELPER_CONF"
  local C=$APP/var/cache/prod
  if [ -L "$C" ]; then rm -f "$C"; [ -d "$C.l1real" ] && mv "$C.l1real" "$C"; fi
  find /home/clp/services/nginx/sites-enabled "$APP/templates" -name '.*clp-phpctl.tmp.*' -exec rm -f {} + 2>/dev/null
  systemctl start clp-phpctl-patcher.path clp-phpctl-patcher.timer 2>/dev/null
  $P apply --wait 60 >/dev/null 2>&1
  rm -rf "$S"
}
trap restore_all EXIT

marker_set() { # MODE: live empty dead g664 o666 nobody symlink missing
  rm -f "$MK" "$S/real-marker"
  case $1 in
    live)    echo $$ >"$MK"; chmod 644 "$MK" ;;
    empty)   : >"$MK"; chmod 644 "$MK" ;;
    dead)    echo 999999 >"$MK"; chmod 644 "$MK" ;;
    g664)    echo $$ >"$MK"; chmod 664 "$MK" ;;
    o666)    echo $$ >"$MK"; chmod 666 "$MK" ;;
    nobody)  echo $$ >"$MK"; chmod 644 "$MK"; chown nobody "$MK" ;;
    symlink) echo $$ >"$S/real-marker"; chmod 644 "$S/real-marker"; ln -s "$S/real-marker" "$MK" ;;
    missing) ;;
  esac
}
state_seen() { CLP_PHPCTL_STATE=/tmp/zz-l8 "$CLP" --help 2>&1 | sed -n 's/.*State: \([^ ]*\).*/\1/p'; }

echo "################ L8: test hooks and overrides are inert without the root-owned marker"
marker_set live;    check "marker with a live pid: STATE override honoured" /tmp/zz-l8 "$(state_seen)"
marker_set empty;   check "empty marker (manual debugging): honoured" /tmp/zz-l8 "$(state_seen)"
for m in missing dead g664 o666 nobody symlink; do
  marker_set $m;    check "marker '$m': STATE override ignored" /var/lib/clp-phpctl "$(state_seen)"
done
marker_set missing
LOGSEEN=$(CLP_PHPCTL_LOG=/tmp/zz-l8.log CLP_PHPCTL_LOCK=/tmp/zz-l8.lock "$CLP" --help 2>&1)
checkg "LOG/LOCK overrides ignored without marker" '*Log: /var/log/clp-phpctl.log*Lock: /run/clp-phpctl-locks/clp-phpctl.lock*' "$LOGSEEN"

echo "# CLI test_pause hook (CLP_PHPCTL_TEST_PAUSE_AFTER)"
pause_try() { CLP_PHPCTL_TEST_PAUSE_AFTER=zz timeout 4 bash -c '. /workspace/src/lib/common.sh; . /workspace/src/lib/journal.sh; STATE_DIR=$1; test_pause zz; echo returned' _ "$S" 2>&1; echo "rc=$?"; }
marker_set missing; out=$(pause_try); checkg "pause hook ignored without marker (returns at once)" '*returned*rc=0*' "$(echo "$out" | tr '\n' ' ')"
check "no pause file written without marker" absent "$(file_state "$S/test-paused-zz")"
marker_set live; out=$(pause_try); kill_sleepers; checkg "pause hook active with marker (blocks until timeout)" '*rc=124*' "$(echo "$out" | tr '\n' ' ')"
check "pause file written with marker" yes "$([ -f "$S/test-paused-zz" ] && echo yes || echo no)"
rm -f "$S/test-paused-zz"

echo "# CLI test_flag / test_env (FAIL_AFTER_INSTALL, MISSING_EXT, SURY_KEY_URL, SURY_FPR_FILE)"
tf() { CLP_PHPCTL_TEST_FAIL_AFTER_INSTALL=1 CLP_PHPCTL_TEST_MISSING_EXT=redis CLP_PHPCTL_TEST_SURY_KEY_URL=http://x CLP_PHPCTL_SURY_FPR_FILE=/nonexistent bash -c '. /workspace/src/lib/common.sh; test_flag CLP_PHPCTL_TEST_FAIL_AFTER_INSTALL && a=on || a=off; echo "$a|$(test_env CLP_PHPCTL_TEST_MISSING_EXT none)|$(test_env CLP_PHPCTL_TEST_SURY_KEY_URL none)|$(test_env CLP_PHPCTL_SURY_FPR_FILE none)"'; }
marker_set missing; check "hooks off without marker" "off|none|none|none" "$(tf)"
marker_set live;    check "hooks on with marker"    "on|redis|http://x|/nonexistent" "$(tf)"
marker_set missing
out=$(CLP_PHPCTL_TEST_MISSING_EXT=redis "$CLP" switch 8.3 sury --dry-run 2>&1); check "forced missing extension has no effect without marker (dry-run ok)" 0 "$?"
marker_set live
out=$(CLP_PHPCTL_SURY_FPR_FILE="$S/wrong.fpr" "$CLP" --version 2>&1); check "(sanity) CLI still runs with the marker" 0 "$?"

echo "# patcher hooks (CLP_PATCHER_TEST_*)"
marker_set missing; out=$(CLP_PATCHER_TEST_DPKG_BUSY=1 $P apply 2>&1); checkg "patcher dpkg-busy hook ignored without marker" '*' "$out"
check "... and the patcher did not defer" 0 "$(printf '%s' "$out" | grep -c 'deferred')"
marker_set live;    out=$(CLP_PATCHER_TEST_DPKG_BUSY=1 $P apply 2>&1); checkg "patcher dpkg-busy hook works with marker" '*deferred: test hook: dpkg busy*' "$out"

echo "# helper (python): env overrides, helper.conf test_pause_after"
hprobe() { # prints JOBS|pause-env
  CLP_PHPCTL_JOBS=/tmp/zz-l8-jobs python3 -I - "$SRC/helper/clp-phpctl-helper.py" "$S" <<'P'
import importlib.util, sys, os
spec = importlib.util.spec_from_file_location("h", sys.argv[1]); H = importlib.util.module_from_spec(spec)
os.environ["CLP_PHPCTL_JOBS"] = "/tmp/zz-l8-jobs"
spec.loader.exec_module(H)
open(sys.argv[2] + "/h.conf", "w").write("test_pause_after=pin_written\n")
H.CONF = sys.argv[2] + "/h.conf"
print(H.JOBS + "|" + H.cli_env().get("CLP_PHPCTL_TEST_PAUSE_AFTER", "-"))
P
}
marker_set missing; check "helper: JOBS override and helper.conf pause hook ignored" "/var/lib/clp-phpctl/jobs|-" "$(hprobe)"
marker_set live;    check "helper: both honoured with marker" "/tmp/zz-l8-jobs|pin_written" "$(hprobe)"

echo "# install-web.sh: CLP_PHPCTL_BLOCK_FILE override"
bprobe() { CLP_PHPCTL_BLOCK_FILE=/x/block bash -c 'root=/r; eval "$(sed -n "/^test_mode() {/,/^}/p;/^BLOCK_FILE=/p;/^if \[ -n \"\${CLP_PHPCTL_BLOCK_FILE/p" '"$SRC"'/web/install-web.sh)"; echo "$BLOCK_FILE"'; }
marker_set missing; check "installer ignores the block override without marker" /r/nginx/phpctl.block.conf "$(bprobe)"
marker_set live;    check "installer honours it with marker" /x/block "$(bprobe)"
marker_set live

echo "################ L11: panel-critical versions are derived from the panel's own php-fpm unit"
mkdir -p "$S/units"
printf '[Service]\nExecStart=/usr/sbin/php-fpm8.5 -R -F -y /x\nExecReload=/bin/kill -USR2 $MAINPID\n' >"$S/units/clp-php-fpm.service"
check "real system: critical list is exactly the fixed pair" "8.1 8.4" "$(bash -c '. /workspace/src/lib/common.sh; echo "$PANEL_CRITICAL"')"
check "fake panel unit on 8.5: CLI list adds 8.5" "8.1 8.4 8.5" "$(CLP_PHPCTL_UNIT_DIRS=$S/units bash -c '. /workspace/src/lib/common.sh; echo "$PANEL_CRITICAL"')"
marker_set missing
check "without marker the unit override is ignored" "8.1 8.4" "$(CLP_PHPCTL_UNIT_DIRS=$S/units bash -c '. /workspace/src/lib/common.sh; echo "$PANEL_CRITICAL"')"
marker_set live
out=$(CLP_PHPCTL_UNIT_DIRS=$S/units "$CLP" switch 8.5 sury --dry-run 2>&1); rc=$?
check "CLI refuses to switch 8.5 once the panel runs it (exit 2)" 2 "$rc"; checkg "message names CloudPanel" '*used by CloudPanel itself*' "$out"
check "status --json marks 8.5 panel_critical" True "$(CLP_PHPCTL_UNIT_DIRS=$S/units "$CLP" status --json | python3 -c 'import json,sys
print([v for v in json.load(sys.stdin)["versions"] if v["version"]=="8.5"][0]["panel_critical"])')"
check "status --json: 8.5 not critical on the real system" False "$("$CLP" status --json | python3 -c 'import json,sys
print([v for v in json.load(sys.stdin)["versions"] if v["version"]=="8.5"][0]["panel_critical"])')"
check "status --json: 8.5 reason when the panel runs it" "The panel itself runs on it (clp-php-fpm.service)" "$(CLP_PHPCTL_UNIT_DIRS=$S/units "$CLP" status --json | python3 -c 'import json,sys
print([v for v in json.load(sys.stdin)["versions"] if v["version"]=="8.5"][0]["critical_reason"])')"
checkg "CLI refusal for 8.4 gives its reason" '*default command-line PHP*' "$("$CLP" switch 8.4 sury --dry-run 2>&1)"
checkg "human status shows the 8.1 reason" '*panel-critical: The panel itself runs on it*' "$("$CLP" status)"
check "8.1 and 8.4 still need the explicit flag (exit 2)" "2 2" "$("$CLP" switch 8.1 sury --dry-run >/dev/null 2>&1; a=$?; "$CLP" switch 8.4 sury --dry-run >/dev/null 2>&1; echo "$a $?")"
cat >"$S/crit.py" <<'P'
import importlib.util, os, sys
def load(n, p):
    spec = importlib.util.spec_from_file_location(n, p); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m
H = load("h", sys.argv[1]); W = load("w", sys.argv[2]); units = sys.argv[3]
print("helper-real", ",".join(H.panel_critical()), "web-real", ",".join(W.panel_critical()))
os.environ["CLP_PHPCTL_UNIT_DIRS"] = units; W.UNIT_DIRS = (units,)
print("helper-fake", ",".join(H.panel_critical()), "web-fake", ",".join(W.panel_critical()))
try:
    H.check_mutable_version("8.5"); print("helper-8.5 allowed")
except Exception as e:
    print("helper-8.5", getattr(e, "code", e))
print("web-8.5", W.validate_plan_args({"version": "8.5", "source": "sury"}, True)[1])
print("web-8.3", W.validate_plan_args({"version": "8.3", "source": "sury"}, True)[1])
P
out=$(python3 -I "$S/crit.py" $SRC/helper/clp-phpctl-helper.py $SRC/web/clp-phpctl-web.py "$S/units")
check "helper+web real list" "helper-real 8.1,8.4 web-real 8.1,8.4" "$(echo "$out" | sed -n 1p)"
check "helper+web with fake unit" "helper-fake 8.1,8.4,8.5 web-fake 8.1,8.4,8.5" "$(echo "$out" | sed -n 2p)"
check "helper refuses 8.5" "helper-8.5 panel_critical" "$(echo "$out" | sed -n 3p)"
checkg "web refuses 8.5" 'web-8.5 PHP 8.5 is used by CloudPanel itself*' "$(echo "$out" | sed -n 4p)"
check "web accepts 8.3" "web-8.3 None" "$(echo "$out" | sed -n 5p)"

echo "################ L3 / L4 / L6: helper job start race, python -I, status cache"
cat >"$S/jobs.py" <<'P'
import importlib.util, json, os, subprocess, sys, tempfile, threading, time
os.environ["CLP_PHPCTL_JOBS"] = sys.argv[2]; os.environ["CLP_PHPCTL_BIN"] = "/bin/true"
spec = importlib.util.spec_from_file_location("h", sys.argv[1]); H = importlib.util.module_from_spec(spec); spec.loader.exec_module(H)
out = {}
captured = []
real = subprocess.run
def fake(argv, *a, **k):
    if argv and argv[0] == "systemd-run":
        captured.append(argv); return subprocess.CompletedProcess(argv, 0, b"", b"")
    return real(argv, *a, **k)
H.subprocess.run = fake
jid = H.start_job("switch", "8.3", "sury", "panel:test")
argv = captured[0]
out["python_flag_I"] = argv[argv.index(sys.executable) + 1]
out["run_job_after"] = argv[argv.index(sys.executable) + 3]
H.subprocess.run = real
j = H.read_job(jid)
out["young_status"] = H.view_job(j, False)["status"]          # unit not active, but started < grace ago
j["started"] = time.time() - 60; H.write_job(j)
v = H.view_job(H.read_job(jid), False)
out["old_status"] = v["status"]; out["old_note"] = v["note"]
# concurrent writers of one job: unique temp names, never an error, file stays valid
errs = []
def w():
    try:
        for i in range(150):
            jj = H.read_job(jid) or j; jj["n"] = i; H.write_job(jj)
    except Exception as e:
        errs.append(repr(e))
ts = [threading.Thread(target=w) for _ in range(8)]
[t.start() for t in ts]; [t.join() for t in ts]
out["writer_errors"] = len(errs)
out["json_valid"] = isinstance(H.read_job(jid), dict)
out["tmp_left"] = len([n for n in os.listdir(sys.argv[2]) if n.endswith(".tmp")])
print(json.dumps(out))
P
marker_set live
JR=$(python3 -I "$S/jobs.py" $SRC/helper/clp-phpctl-helper.py "$S/jobs"); echo "    $JR"
check "L4 systemd-run starts the job runner with python3 -I" -I "$(echo "$JR" | jsonget python_flag_I)"
check "L4 ... followed by the helper path and --run-job" --run-job "$(echo "$JR" | jsonget run_job_after)"
check "L3 a job younger than the grace period is not 'vanished'" running "$(echo "$JR" | jsonget young_status)"
check "L3 an old job whose unit is gone is marked failed" failed "$(echo "$JR" | jsonget old_status)"
check "L3 ... with the vanished note" "job runner vanished" "$(echo "$JR" | jsonget old_note)"
check "L3 8 concurrent writers: no errors" 0 "$(echo "$JR" | jsonget writer_errors)"
check "L3 ... job file still valid JSON" True "$(echo "$JR" | jsonget json_valid)"
check "L3 ... no temp files left" 0 "$(echo "$JR" | jsonget tmp_left)"

LD=/run/clp-phpctl-locks
rm -f $LD/status.cache
r1=$(helper_call '{"action":"status","args":{}}'); r2=$(helper_call '{"action":"status","args":{}}')
check "L6 first status call is computed" "" "$(echo "$r1" | jsonget data._cached)"
check "L6 second call within the ttl comes from the cache" True "$(echo "$r2" | jsonget data._cached)"
check "L6 cache is a root-only file" "600 root:root" "$(stat -c '%a %U:%G' $LD/status.cache)"
check "L6 cached and fresh answers carry the same versions" "$(echo "$r1" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)["data"]["versions"]))')" "$(echo "$r2" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)["data"]["versions"]))')"
touch -d '-60 seconds' $LD/status.cache
r3=$(helper_call '{"action":"status","args":{}}'); check "L6 an expired cache is recomputed" "" "$(echo "$r3" | jsonget data._cached)"
rm -f $LD/status.cache
for i in 1 2 3 4 5 6; do helper_call '{"action":"status","args":{}}' >"$S/par.$i" & done; wait
unc=0; for i in 1 2 3 4 5 6; do [ -z "$(jsonget data._cached <"$S/par.$i")" ] && unc=$((unc+1)); done
check "L6 six parallel status calls: exactly one CLI run, five served from its result" 1 "$unc"
check "L6 all six answered ok" 6 "$(cat "$S"/par.* | grep -c '"ok": true')"
helper_call '{"action":"status","args":{}}' >/dev/null
r=$(helper_call '{"action":"switch","args":{"version":"8.3","source":"cloudpanel"}}'); JOB=$(echo "$r" | jsonget data.job)
check "L6 starting a job drops the cache" absent "$(file_state $LD/status.cache)"
for i in $(seq 1 60); do st=$(helper_call "{\"action\":\"job\",\"args\":{\"id\":\"$JOB\"}}" | jsonget data.status); [ "$st" != running ] && break; sleep 1; done
check "(job finished ok)" ok "$st"
cat >"$S/rate.py" <<'P'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("w", sys.argv[1]); W = importlib.util.module_from_spec(spec); spec.loader.exec_module(W)
a = [W.rate_ok("mut", W.RATE_MAX, "sessA", W.RATE_GLOBAL) for _ in range(W.RATE_MAX + 2)]
print("A", a.count(True), a.count(False))
print("B-still-ok", W.rate_ok("mut", W.RATE_MAX, "sessB", W.RATE_GLOBAL))
W._rl.clear()
ok = sum(W.rate_ok("mut", W.RATE_MAX, "s%d" % i, W.RATE_GLOBAL) for i in range(5) for _ in range(W.RATE_MAX))
print("global-ok", ok)
print("session-after-global", W.rate_ok("mut", W.RATE_MAX, "late", W.RATE_GLOBAL))
W._rl.clear()
sta = [W.rate_ok("sta", W.STATUS_MAX, "x", W.STATUS_GLOBAL) for _ in range(W.STATUS_MAX + 1)]
print("status", sta.count(True), sta.count(False))
P
out=$(python3 -I "$S/rate.py" $SRC/web/clp-phpctl-web.py)
check "L7 one session gets exactly RATE_MAX mutating calls" "A 10 2" "$(echo "$out" | sed -n 1p)"
check "L7 ... and does not lock out another session" "B-still-ok True" "$(echo "$out" | sed -n 2p)"
check "L7 the global ceiling still stops floods (30 of 50)" "global-ok 30" "$(echo "$out" | sed -n 3p)"
check "L7 ... a further session is refused" "session-after-global False" "$(echo "$out" | sed -n 4p)"
check "L6 status polls are limited per session (30)" "status 30 1" "$(echo "$out" | sed -n 5p)"

echo "################ L5: patcher busy check only reacts to root's real updater"
$P apply --wait 30 >/dev/null 2>&1
( su -s /bin/bash nobody -c 'exec -a "sleep 999 clp-update cloudpanel.postinst" sleep 120' ) & NB=$!; sleep 1
out=$($P apply 2>&1); check "a non-root process whose argv mentions clp-update does not stall the patcher" 0 "$(printf '%s' "$out" | grep -c 'CloudPanel update is running')"
check "(the decoy is really running as nobody)" 1 "$(ps -eo user:20,args | grep 'clp-update' | grep -v grep | grep -c '^nobody')"
pkill -u nobody -f 'sleep 120' 2>/dev/null; wait $NB 2>/dev/null
( exec -a "/bin/bash /usr/bin/clp-update" sleep 60 ) & RB=$!; sleep 1
out=$($P apply 2>&1); checkg "root's own '/bin/bash /usr/bin/clp-update' still defers the patcher" '*deferred: a CloudPanel update is running*' "$out"
kill $RB 2>/dev/null; wait $RB 2>/dev/null
( exec -a "/bin/bash /var/lib/dpkg/info/cloudpanel.postinst configure" sleep 60 ) & RB=$!; sleep 1
out=$($P apply 2>&1); checkg "root's cloudpanel.postinst still defers it" '*deferred: a CloudPanel update is running*' "$out"
kill $RB 2>/dev/null; wait $RB 2>/dev/null
( exec -a "/bin/bash /home/x/clp-update" sleep 60 ) & RB=$!; sleep 1
out=$($P apply 2>&1); check "root process with another path does not defer (anchored command line)" 0 "$(printf '%s' "$out" | grep -c 'CloudPanel update is running')"
kill $RB 2>/dev/null; wait $RB 2>/dev/null

echo "################ L1: patcher file operations in clp-writable directories"
systemctl stop clp-phpctl-patcher.path clp-phpctl-patcher.timer
$P apply --wait 30 >/dev/null 2>&1
snapshot applied
mode_owner() { local f; for f in "${FILES[@]}"; do stat -c '%a %U:%G' "$f"; done | tr '\n' ';'; }
MO=$(mode_owner)
echo KEEP >"$VICTIM"; chmod 600 "$VICTIM"
cat >"$S/plant.py" <<'P'
# runs as the clp user: as soon as a patcher run exists, plant symlinks to the victim under the OLD predictable temp names
# (.<file>.clp-phpctl.tmp.<pid>) and a range of other names in every clp-writable directory the patcher writes to
import os, sys, time
victim = sys.argv[1]; dirs = [(d, n) for d, n in (("/home/clp/services/nginx/sites-enabled", "cloudpanel.conf"),
         ("/home/clp/htdocs/app/files/templates/Frontend/Partial", "header.html.twig"),
         ("/home/clp/htdocs/app/files/templates/Admin/Partial", "header.html.twig"))]
end = time.time() + 40
def pids():
    out = []
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                if b"clp-phpctl-patcher" in open("/proc/%s/cmdline" % p, "rb").read(): out.append(int(p))
            except OSError: pass
    return out
planted = set()
while time.time() < end:
    for pid in pids() or []:
        for d, n in dirs:
            for suffix in (str(pid), str(pid + 1)):
                path = "%s/.%s.clp-phpctl.tmp.%s" % (d, n, suffix)
                try: os.symlink(victim, path); planted.add(path)
                except OSError: pass
    time.sleep(0.001)
P
su -s /bin/bash clp -c "python3 -I $S/plant.py $VICTIM" & PL=$!
sleep 1
$P remove --wait 30 >/dev/null 2>&1; check "remove under symlink planting ok" 0 "$?"
$P apply --wait 30 >/dev/null 2>&1; check "apply under symlink planting ok" 0 "$?"
kill $PL 2>/dev/null; pkill -f "$S/plant.py" 2>/dev/null; wait $PL 2>/dev/null
check "victim file untouched (no write through a planted symlink)" KEEP "$(cat "$VICTIM")"
check "victim mode/owner untouched" "600 root:root" "$(stat -c '%a %U:%G' "$VICTIM")"
check "patcher state applied" yes "$(is_applied && echo yes || echo no)"
check "files after remove+apply equal the applied snapshot" 1 "$(snap_same applied)"
check "mode and owner of the three files preserved" "$MO" "$(mode_owner)"
check "no regular temp files of the patcher left behind (only our planted symlinks)" 0 "$(find /home/clp/services/nginx/sites-enabled "$APP/templates" -name '.*clp-phpctl.tmp.*' -type f | wc -l)"
find /home/clp/services/nginx/sites-enabled "$APP/templates" -name '.*clp-phpctl.tmp.*' -exec rm -f {} + 2>/dev/null
echo "# primitive used for staging: install -T replaces a planted symlink instead of writing through it"
echo NEW >"$S/new"; echo KEEP >"$S/v2"; ln -s "$S/v2" "$S/dest"; install -T -m 644 "$S/new" "$S/dest"
check "install -T over a symlink: victim intact" KEEP "$(cat "$S/v2")"
check "install -T over a symlink: destination is now a regular file" "regular file NEW" "$(stat -c '%F' "$S/dest") $(cat "$S/dest")"
check "stage_file in the patcher uses install -T with a 96-bit random name" 2 "$(grep -c 'head -c 12 /dev/urandom\|install -T -m' $P)"
check "no predictable \$\$ temp names left in the patcher" 0 "$(grep -c 'clp-phpctl.tmp.\$\$' $P)"

echo "# a staged file that the clp user rewrites before the install is detected; nothing changes"
$P remove --wait 30 >/dev/null 2>&1; snapshot unpatched
cat >"$S/poll.py" <<'P'
import os, time
dirs = ["/home/clp/services/nginx/sites-enabled", "/home/clp/htdocs/app/files/templates/Frontend/Partial", "/home/clp/htdocs/app/files/templates/Admin/Partial"]
end = time.time() + 40
while time.time() < end:
    for d in dirs:
        try: names = os.listdir(d)
        except OSError: continue
        for n in names:
            if ".clp-phpctl.tmp." in n and not os.path.islink(os.path.join(d, n)):
                try:
                    with open(os.path.join(d, n), "w") as f: f.write("tampered by clp\n")
                except OSError: pass
    time.sleep(0.001)
P
su -s /bin/bash clp -c "python3 -I $S/poll.py" & PO=$!
sleep 1
$P apply --wait 30 >"$S/tamper.out" 2>&1; rc=$?
kill $PO 2>/dev/null; pkill -f "$S/poll.py" 2>/dev/null; wait $PO 2>/dev/null
check "apply with a tampered staged file exits 1" 1 "$rc"
check "files unchanged (still the unpatched snapshot)" 1 "$(snap_same unpatched)"
check "state paused with the staged-file reason" "paused" "$(state)"
checkg "reason names the staged file" '*staged file*' "$(reason)"
find /home/clp/services/nginx/sites-enabled "$APP/templates" -name '.*clp-phpctl.tmp.*' -exec rm -f {} + 2>/dev/null
$P apply --wait 30 >/dev/null 2>&1; check "without interference the next apply works" 0 "$?"
check "applied again, identical to the earlier applied snapshot" 1 "$(snap_same applied)"

echo "# the Twig cache purge does not follow symlinks"
C=$APP/var/cache/prod
cp -a "$C" "$S/decoy"; mkdir -p "$S/decoy/twig"; echo keep >"$S/decoy/twig/keep"; chown -R clp:clp "$S/decoy"
mv "$C" "$C.l1real"; ln -s "$S/decoy" "$C"
T0=$(date -u +%FT%TZ)
$P remove --wait 30 >/dev/null 2>&1; rc=$?
rm -f "$C"; mv "$C.l1real" "$C"
check "remove with var/cache/prod replaced by a symlink still ends ok" 0 "$rc"
check "directory behind the symlink was not purged" keep "$(cat "$S/decoy/twig/keep" 2>/dev/null)"
check "patcher logged that it refused to purge through the symlink" 1 "$(awk -v t="$T0" '$1>=t && /not purging the Twig cache/ {n++} END{print (n>0)}' $LOGF)"
mkdir -p "$S/decoy2"; echo keep >"$S/decoy2/keep"; chown -R clp:clp "$S/decoy2"
rm -rf "$C/twig"; ln -s "$S/decoy2" "$C/twig"
$P apply --wait 30 >/dev/null 2>&1; rc=$?
check "apply with prod/twig replaced by a symlink ends ok" 0 "$rc"
check "the symlink target kept its content" keep "$(cat "$S/decoy2/keep")"
check "prod/twig is a real directory again, owned by clp" "directory clp:clp" "$(stat -c '%F %U:%G' "$C/twig")"
check "panel still serves /login" 200 "$(req none /login)"
check "applied again" yes "$(is_applied && echo yes || echo no)"
systemctl start clp-phpctl-patcher.path clp-phpctl-patcher.timer

echo "################ L9: sandboxing of the patcher and helper units"
sc() { systemd-analyze security "$1" --no-pager 2>/dev/null | sed -n 's/.*Overall exposure level for [^:]*: \([0-9.]*\) .*/\1/p'; }
PS=$(sc clp-phpctl-patcher.service); HS=$(sc clp-phpctl-helper@x.service)
echo "    exposure: patcher $PS (was 9.6), helper@ $HS (was 7.9)"
check "patcher exposure <= 5.0" 1 "$(awk -v s="$PS" 'BEGIN{print (s+0>0 && s+0<=5.0)}')"
check "helper@ exposure <= 6.0" 1 "$(awk -v s="$HS" 'BEGIN{print (s+0>0 && s+0<=6.0)}')"
ush() { systemctl show "$1" -p "$2" --value; }
check "patcher: ProtectSystem=strict" strict "$(ush clp-phpctl-patcher.service ProtectSystem)"
check "patcher: NoNewPrivileges" yes "$(ush clp-phpctl-patcher.service NoNewPrivileges)"
check "patcher: RestrictNamespaces" yes "$(ush clp-phpctl-patcher.service RestrictNamespaces)"
check "helper@: capability bound set trimmed (no CAP_SYS_MODULE/CAP_NET_ADMIN/CAP_SYS_BOOT)" 0 "$(ush clp-phpctl-helper@x.service CapabilityBoundingSet | grep -Ec 'cap_sys_module|cap_net_admin|cap_sys_boot|cap_sys_time')"
check "helper@: ProtectKernelTunables + RestrictNamespaces" "yes yes" "$(ush clp-phpctl-helper@x.service ProtectKernelTunables) $(ush clp-phpctl-helper@x.service RestrictNamespaces)"
echo "# the sandboxed patcher service really works end to end (remove, then the service itself re-applies; lint + nginx -t + reload + health)"
systemctl reset-failed clp-phpctl-patcher.service 2>/dev/null
$P remove --wait 30 >/dev/null 2>&1; check "unpatched" yes "$(is_unpatched && echo yes || echo no)"
systemctl start clp-phpctl-patcher.service; rc=$?
check "systemctl start of the sandboxed service returns 0" 0 "$rc"
check "service Result=success" success "$(ush clp-phpctl-patcher.service Result)"
check "service re-applied everything" yes "$(is_applied && echo yes || echo no)"
check "files equal the applied snapshot" 1 "$(snap_same applied)"
check "panel /phpctl/ anon 302, /login 200" "302 200" "$(req none /phpctl/) $(req none /login)"
check "service log has no sandbox errors (Read-only file system / Operation not permitted)" 0 "$(journalctl -u clp-phpctl-patcher.service --since '-3min' --no-pager 2>/dev/null | grep -Ec 'Read-only file system|Operation not permitted|Permission denied')"
echo "# the sandboxed helper really works: status, doctor, a job and a plan through the socket"
check "helper status ok" True "$(helper_call '{"action":"status","args":{}}' | jsonget ok)"
check "helper doctor answers" True "$(helper_call '{"action":"doctor","args":{}}' | jsonget ok)"
check "helper plan 8.3 sury ok" 0 "$(helper_call '{"action":"plan","args":{"version":"8.3","source":"sury"}}' | jsonget data._exit_code)"

echo "################ free space before saving a state"
marker_set live
cat >"$S/free.sh" <<'P'
. /workspace/src/lib/common.sh; . /workspace/src/lib/prune.sh
CONF_MAIN=$1; CONF_HELPER=/nonexistent
printf 'min_free_mb=1\n' >"$CONF_MAIN";        free_space_check >/dev/null; echo "low-threshold rc=$?"
printf 'min_free_mb=99999999\n' >"$CONF_MAIN"; m=$(free_space_check); echo "high-threshold rc=$? msg=$m"
rm -f "$CONF_MAIN"; free_space_check >/dev/null; echo "default rc=$?"
P
out=$(bash "$S/free.sh" "$S/free.conf" | tr '\n' '|')
checkg "free_space_check passes with a low threshold" 'low-threshold rc=0|*' "$out"
checkg "refuses with a clear message above the free space" '*high-threshold rc=1 msg=not enough free disk space for the pre-switch state:*min_free_mb*Nothing was changed.*' "$out"
checkg "default threshold passes on this container" '*default rc=0*' "$out"
BEFORE=$(find "$ST/8.3" -maxdepth 1 | sort | md5sum)
printf 'min_free_mb=99999999\n' >"$CONF"
out=$("$CLP" switch 8.3 sury --yes 2>&1); rc=$?
check "real switch refused (exit 1)" 1 "$rc"
checkg "message says not enough free disk space" '*not enough free disk space*' "$out"
out=$("$CLP" switch 8.3 sury --yes --json 2>&1); check "--json: ok=false, changed=false" "False False" "$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["ok"], d.get("changed"))')"
check "no state directory, journal or pin created" "$BEFORE absent absent" "$(find "$ST/8.3" -maxdepth 1 | sort | md5sum) $(file_state "$PINF") $(file_state "$ST/8.3/pending.json")"
check "8.3 untouched (cloudpanel)" cloudpanel "$(src83)"
check "dry-run is not subject to the check" 0 "$("$CLP" switch 8.3 cloudpanel --dry-run >/dev/null 2>&1; echo $?)"
rm -f "$CONF"; [ -f "$S/conf.bak" ] && cp -p "$S/conf.bak" "$CONF"

echo "################ L10: restart notice in the web dialog"
checkg "plan dialog warns about the fpm restart" '*php*-fpm is restarted during the switch*drop requests that are in flight*' "$(tr '\n' ' ' <$SRC/web/static/app.js)"
check "plan and rollback dialogs both use the notice" 2 "$(grep -c "+ restartNotice(version)" $SRC/web/static/app.js)"
check "installed copy of app.js has it" 1 "$(grep -c 'function restartNotice' /opt/clp-php-chooser/web/static/app.js)"

echo "################ I1 / I2 / I3: documented behaviour"
check "I1 docs state that clp has NOPASSWD sudo (known gap)" 1 "$([ "$(grep -c 'NOPASSWD' /workspace/docs/web-addon.md)" -ge 1 ] && echo 1 || echo 0)"
n=0; for pat in 'php-sury.list' 'clp-phpctl-sury.gpg' '10-clp-phpctl-<ver>.pref' '/var/lib/clp-phpctl (saved' 'audit log'; do grep -qF -- "$pat" $SRC/web/uninstall-web.sh && n=$((n+1)); done
check "I2 uninstall prints what it keeps (Sury list, key, pins, state, audit log)" 5 "$n"
check "I3 doctor --help states the one write" 1 "$("$CLP" doctor --help | grep -c 'first run it records')"
BL=$ST/cloudpanel-pref.sha256
cp -p "$BL" "$S/bl.bak" 2>/dev/null
rm -f "$BL"; "$CLP" doctor >/dev/null 2>&1
check "I3 first doctor run creates the baseline" yes "$([ -s "$BL" ] && echo yes || echo no)"
H1=$(sha256sum "$BL" | cut -c1-16); M1=$(stat -c %Y "$BL"); sleep 1
"$CLP" doctor >/dev/null 2>&1
check "I3 later runs leave it unchanged" "$H1 $M1" "$(sha256sum "$BL" | cut -c1-16) $(stat -c %Y "$BL")"
[ -f "$S/bl.bak" ] && cp -p "$S/bl.bak" "$BL"
summary
