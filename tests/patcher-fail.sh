#!/usr/bin/env bash
# (e) failure injection, (f) deferred states, (g) apt hook. Run in the container.
. "$(dirname "${BASH_SOURCE[0]}")/patcher-lib.sh"
systemctl stop clp-phpctl-patcher.path clp-phpctl-patcher.timer     # keep the watcher out of the way; restored at the end
$P remove >/dev/null 2>&1; cache_purge; snapshot pristine
setup_users
fresh() { restore_snapshot pristine; rm -f /var/lib/clp-phpctl/pending; cache_purge; }
nginx_ok() { nginx -t -c /home/clp/services/nginx/nginx.conf >/dev/null 2>&1 && echo 0 || echo 1; }
stale_tmp() { find /home/clp/services/nginx/sites-enabled "$APP/templates" -name '.*clp-phpctl.tmp.*' | wc -l; }

echo "### (e) failure injection"
for hook in NGINX_FAIL RELOAD_FAIL HEALTH_FAIL; do
  fresh
  env CLP_PATCHER_TEST_$hook=1 $P apply >/tmp/pt_$hook.txt 2>&1; rc=$?
  check "$hook: exit non-zero" 1 $rc
  check "$hook: byte-identical rollback" 1 "$(snap_same pristine)"
  check "$hook: state paused, rolled back" paused "$(state)"
  checkg "$hook: reason" "*rolled back*" "$(reason)"
  check "$hook: nginx -t ok after rollback" 0 "$(nginx_ok)"
  check "$hook: panel /login 200" 200 "$(req none /login)"
  login pt_admin >/dev/null; check "$hook: no link" 0 "$(page pt_admin /dashboard | nlinks)"
  check "$hook: no stale temp files" 0 "$(stale_tmp)"
  echo "    reason: $(reason)"
done
fresh
env CLP_PATCHER_TEST_NGINX_FAIL=1 $P apply >/dev/null 2>&1
$P apply >/dev/null 2>&1; check "after failure, plain apply works" 0 $?
check "applied" applied "$(state)"

echo "### SIGKILL mid-way"
fresh
env CLP_PATCHER_TEST_KILL_AT=after_temp $P apply >/tmp/pt_k1.txt 2>&1; rc=$?
check "killed after temp written: exit 137" 137 $rc
check "stale temp exists" 1 "$([ "$(stale_tmp)" -gt 0 ] && echo 1 || echo 0)"
check "real files untouched" 1 "$(snap_same pristine)"
$P apply >/dev/null 2>&1; check "next run exit" 0 $?
check "stale temps cleaned" 0 "$(stale_tmp)"
check "applied after recovery" applied "$(state)"
check "live applied" yes "$(is_applied && echo yes || echo no)"
fresh
env CLP_PATCHER_TEST_KILL_AT=after_nginx_mv $P apply >/tmp/pt_k2.txt 2>&1; rc=$?
check "killed after nginx replaced: exit 137" 137 $rc
check "pending marker left" 1 "$([ -f /var/lib/clp-phpctl/pending ] && echo 1 || echo 0)"
$P apply >/dev/null 2>&1; check "next run exit" 0 $?
check "pending cleared" 0 "$([ -f /var/lib/clp-phpctl/pending ] && echo 1 || echo 0)"
check "applied after recovery" yes "$(is_applied && echo yes || echo no)"
check "stale temps cleaned" 0 "$(stale_tmp)"
check "nginx -t" 0 "$(nginx_ok)"
login pt_admin >/dev/null; check "admin sees link" 1 "$(page pt_admin /dashboard | nlinks)"
check "no work dirs left" 0 "$(ls -d /var/lib/clp-phpctl/work.* 2>/dev/null | wc -l)"

echo "### (f) deferred states"
fresh
env CLP_PATCHER_TEST_DPKG_BUSY=1 $P apply >/tmp/pt_f1.txt 2>&1; rc=$?
check "dpkg busy hook: exit 0" 0 $rc; checkg "logs deferred" "*deferred*" "$(cat /tmp/pt_f1.txt)"; check "files unchanged" 1 "$(snap_same pristine)"
sleep 300 </var/lib/dpkg/lock-frontend & LK=$!
sleep 1
$P apply >/tmp/pt_f2.txt 2>&1; rc=$?
check "dpkg lock held: exit 0" 0 $rc; checkg "logs deferred (lock)" "*deferred*lock*" "$(cat /tmp/pt_f2.txt)"; check "files unchanged" 1 "$(snap_same pristine)"
S=$(date +%s); $P apply --wait 4 >/dev/null 2>&1; E=$(date +%s)
check "--wait waits then defers (>=4s)" 1 "$([ $((E-S)) -ge 4 ] && echo 1 || echo 0)"
kill $LK 2>/dev/null; wait $LK 2>/dev/null
systemctl stop clp-nginx
$P apply >/tmp/pt_f3.txt 2>&1; rc=$?
check "clp-nginx stopped: exit 0" 0 $rc; checkg "logs deferred (nginx)" "*deferred*clp-nginx*" "$(cat /tmp/pt_f3.txt)"; check "files unchanged" 1 "$(snap_same pristine)"
systemctl start clp-nginx; sleep 2
check "panel back" 200 "$(req none /login)"
# update in progress: root's process with the updater's command line (L5: only that counts, not any process mentioning clp-update)
bash -c 'exec -a "/bin/bash /usr/bin/clp-update" sleep 20' & UP=$!; sleep 1
$P apply >/tmp/pt_f4.txt 2>&1; rc=$?
check "update process running: exit 0" 0 $rc; checkg "logs deferred (update)" "*deferred*update*" "$(cat /tmp/pt_f4.txt)"; check "files unchanged" 1 "$(snap_same pristine)"
kill $UP 2>/dev/null; wait $UP 2>/dev/null
# wait-then-proceed: busy for 5s, --wait 30 must apply once idle
bash -c 'exec -a "/bin/bash /usr/bin/clp-update" sleep 5' & 
S=$(date +%s); $P apply --wait 30 >/dev/null 2>&1; rc=$?; E=$(date +%s)
check "waits for update to end, then applies" yes "$([ $rc = 0 ] && is_applied && [ $((E-S)) -ge 4 ] && echo yes || echo no)"

echo "### (g) apt hook"
check "hook file" 1 "$([ -f /etc/apt/apt.conf.d/99clp-phpctl ] && echo 1 || echo 0)"
$P remove >/dev/null 2>&1; cache_purge
systemctl start clp-phpctl-patcher.path 2>/dev/null; systemctl stop clp-phpctl-patcher.path
PKG=$(dpkg-query -W -f='${Package}\n' bc less nano 2>/dev/null | head -1); echo "    package: $PKG"
T0=$(date -u +%FT%TZ)
apt-get install --reinstall -y "$PKG" >/tmp/pt_apt.txt 2>&1; rc=$?
tail -2 /tmp/pt_apt.txt | sed 's/^/    apt: /'
check "apt reinstall exit" 0 $rc
wait_for 60 is_applied; check "hook triggered the patcher (applied by itself)" 0 $?
# the hook must never fail apt, even when the patcher is broken
sleep 8; mv "$P" "$P.off"; mv /opt/clp-php-chooser/patcher/clp-phpctl-patcher /opt/clp-php-chooser/patcher/clp-phpctl-patcher.off 2>/dev/null
apt-get install --reinstall -y "$PKG" >/tmp/pt_apt2.txt 2>&1; rc=$?
check "apt succeeds although patcher is missing" 0 $rc
sleep 6; checkg "service failed (as expected)" "*failed*" "$(systemctl is-failed clp-phpctl-patcher.service)"
mv /opt/clp-php-chooser/patcher/clp-phpctl-patcher.off /opt/clp-php-chooser/patcher/clp-phpctl-patcher; mv "$P.off" "$P" 2>/dev/null || ln -sfn /opt/clp-php-chooser/patcher/clp-phpctl-patcher "$P"
systemctl reset-failed clp-phpctl-patcher.service
# failing patcher (apply fails) must not fail apt either
$P remove >/dev/null 2>&1; cache_purge
CLP_PATCHER_TEST_NGINX_FAIL=1 systemctl set-environment CLP_PATCHER_TEST_NGINX_FAIL=1
apt-get install --reinstall -y "$PKG" >/tmp/pt_apt3.txt 2>&1; rc=$?
check "apt succeeds although patcher fails" 0 $rc
sleep 12; systemctl unset-environment CLP_PATCHER_TEST_NGINX_FAIL
$P apply >/dev/null 2>&1; check "recovered with plain apply" yes "$(is_applied && echo yes || echo no)"
systemctl start clp-phpctl-patcher.path clp-phpctl-patcher.timer
cleanup_users
summary
