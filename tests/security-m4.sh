#!/usr/bin/env bash
# M4: lock files are root-only. An unprivileged user can neither open nor flock any of them.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/security-lib.sh"
LD=/run/clp-phpctl-locks
trap 'pkill -f "flock $LD" 2>/dev/null; true' EXIT
# provoke every creator once: CLI (mutating command), patcher, helper (spawn lock via a no-op job)
touch /run/clp-phpctl.lock /run/clp-phpctl-patcher.lock /run/clp-phpctl-spawn.lock; chmod 644 /run/clp-phpctl*.lock   # legacy world-readable files
"$CLP" switch 8.3 cloudpanel --yes >/dev/null 2>&1
/usr/local/sbin/clp-phpctl-patcher apply --quiet >/dev/null 2>&1
r=$(helper_call '{"action":"switch","args":{"version":"8.3","source":"cloudpanel"}}'); JOB=$(echo "$r" | jsonget data.job)
for i in $(seq 1 60); do st=$(helper_call "{\"action\":\"job\",\"args\":{\"id\":\"$JOB\"}}" | jsonget data.status); [ "$st" != running ] && break; sleep 1; done

check "legacy /run/clp-phpctl*.lock files are gone" 0 "$(ls /run/clp-phpctl*.lock 2>/dev/null | wc -l)"
check "lock dir mode/owner" "700 root:root" "$(stat -c '%a %U:%G' $LD)"
for f in clp-phpctl.lock patcher.lock spawn.lock; do
  check "$f exists" yes "$([ -f $LD/$f ] && echo yes || echo no)"
  check "$f mode/owner" "600 root:root" "$(stat -c '%a %U:%G' $LD/$f)"
done
check "no other lock files under /run/clp*" "" "$(find /run -maxdepth 2 -name '*.lock' -path '*clp-phpctl*' ! -path "$LD/*" 2>/dev/null)"

probe() { # USER PATH -> errno name or OK
  su -s /bin/bash "$1" -c "python3 -I -c '
import os, fcntl, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY); fcntl.flock(fd, fcntl.LOCK_SH); print(\"OK\")
except OSError as e:
    import errno; print(errno.errorcode[e.errno])
' $2" 2>&1
}
for u in nobody clp-phpctl clp; do
  for f in clp-phpctl.lock patcher.lock spawn.lock; do
    checkg "$u cannot open/flock $f" 'EACCES' "$(probe $u $LD/$f)"
  done
  check "$u cannot create files in the lock dir" 1 "$(su -s /bin/bash $u -c "touch $LD/x" >/dev/null 2>&1; [ $? -ne 0 ] && echo 1 || echo 0)"
done
check "web service user needs none of them (web service still answers)" 200 "$(curl -sk -o /dev/null -w '%{http_code}' --unix-socket /run/clp-phpctl/web.sock http://localhost/phpctl/ 2>/dev/null || echo 000)"

echo "# --- permissions are repaired at start"
chmod 755 $LD; chmod 666 $LD/clp-phpctl.lock $LD/patcher.lock $LD/spawn.lock
"$CLP" switch 8.3 cloudpanel --yes >/dev/null 2>&1
/usr/local/sbin/clp-phpctl-patcher apply --quiet >/dev/null 2>&1
helper_call '{"action":"jobs","args":{}}' >/dev/null
check "dir repaired" 700 "$(stat -c %a $LD)"
check "clp-phpctl.lock + patcher.lock repaired" "600 600" "$(stat -c %a $LD/clp-phpctl.lock) $(stat -c %a $LD/patcher.lock)"
r=$(helper_call '{"action":"switch","args":{"version":"8.3","source":"cloudpanel"}}'); sleep 8
check "spawn.lock repaired by the helper" 600 "$(stat -c %a $LD/spawn.lock)"

echo "# --- the mutating-command lock still gives exit 5 for two root processes"
( flock $LD/clp-phpctl.lock sleep 20 ) & sleep 1
"$CLP" switch 8.3 sury --dry-run >/dev/null 2>&1; check "CLI collision exit code" 5 "$?"
"$CLP" rollback 8.3 >/dev/null 2>&1; check "rollback collision exit code" 5 "$?"
"$CLP" recover >/dev/null 2>&1; check "recover collision exit code" 5 "$?"
r=$(helper_call '{"action":"switch","args":{"version":"8.3","source":"sury"}}'); check "helper reports busy" busy "$(echo "$r" | jsonget error)"
wait
/usr/local/sbin/clp-phpctl-patcher apply --quiet >/dev/null 2>&1; check "patcher still works (exit 0)" 0 "$?"
check "apt hook / patcher service still runs" 0 "$(systemctl start clp-phpctl-patcher.service; echo $?)"
check "after the lock is free the CLI works again" 0 "$("$CLP" switch 8.3 sury --dry-run >/dev/null 2>&1; echo $?)"
summary
