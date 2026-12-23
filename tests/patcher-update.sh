#!/usr/bin/env bash
# (c) simulated CloudPanel update (path unit, timer), (d) changed anchors. Run in the container (never stops the container).
. "$(dirname "${BASH_SOURCE[0]}")/patcher-lib.sh"
VER=$(dpkg-query -W -f='${Version}' cloudpanel)
PR=/var/lib/clp-phpctl/pristine/$VER
LOGF=/var/log/clp-phpctl-patcher.log
runs_since() { awk -v t="$1" '$1>=t && /apply:/ {n++} END{print n+0}' "$LOGF"; }
$P apply --wait 30 >/dev/null 2>&1
snapshot patched
check "start: applied" yes "$(is_applied && echo yes || echo no)"
setup_users

simulate_update() { # mimics cloudpanel.postinst updateCloudPanel: stop services, mv app app_bak, fresh copy with pristine files, wipe cache
  systemctl stop clp-nginx clp-php-fpm
  rm -rf /home/clp/htdocs/app_bak; mv /home/clp/htdocs/app /home/clp/htdocs/app_bak
  cp -a /home/clp/htdocs/app_bak /home/clp/htdocs/app
  cp "$PR/nginx.pristine" /home/clp/services/nginx/sites-enabled/cloudpanel.conf.new && mv -f /home/clp/services/nginx/sites-enabled/cloudpanel.conf.new "$VHOST"
  cp "$PR/twig-frontend.pristine" "$TW_F"; cp "$PR/twig-admin.pristine" "$TW_A"
  rm -rf $APP/var/cache/*; rm -f /home/clp/htdocs/app/files/var/sessions/sess_*   # (all sessions dropped, as the update does)
  chown -R clp:clp /home/clp/htdocs/app
  sleep 3
  systemctl start clp-php-fpm clp-nginx
}

echo "### (c1) full simulated update, path unit must re-apply on its own"
systemctl stop clp-phpctl-patcher.timer     # prove the PATH unit alone does it
T0=$(date -u +%FT%TZ); S0=$(date +%s)
simulate_update
T_UP=$(date +%s)
wait_for 150 is_applied; ok=$?
S1=$(date +%s)
check "path unit re-applied without help" 0 $ok
echo "    seconds from update start to re-applied: $((S1-S0)) (from services back up: $((S1-T_UP)))"
check "state applied" applied "$(state)"
check "files == patched snapshot" 1 "$(snap_same patched)"
check "nginx -t" 0 "$(nginx -t -c /home/clp/services/nginx/nginx.conf >/dev/null 2>&1; echo $?)"
check "panel /login 200" 200 "$(req none /login)"
check "/phpctl/ anon 302" 302 "$(req none /phpctl/)"
sleep 8
echo "    patcher runs since update start: $(runs_since "$T0") (loop check)"
[ "$(runs_since "$T0")" -le 4 ] && r=ok || r=loop; check "no trigger loop (<=4 runs)" ok $r
login pt_admin >/dev/null; login pt_user >/dev/null
check "admin sees link after update" 1 "$(page pt_admin /dashboard | nlinks)"
check "user does not see link" 0 "$(page pt_user /dashboard | nlinks)"
rm -rf /home/clp/htdocs/app_bak

echo "### (c2) fallback timer (path unit stopped, timer shortened by a drop-in during the test only)"
systemctl stop clp-phpctl-patcher.path
$P remove >/dev/null 2>&1                      # back to pristine files, as an update would leave them
cache_purge
check "pristine before timer test" yes "$(is_unpatched && echo yes || echo no)"
mkdir -p /etc/systemd/system/clp-phpctl-patcher.timer.d
printf '[Timer]\nOnBootSec=\nOnUnitInactiveSec=\nOnActiveSec=15s\n' >/etc/systemd/system/clp-phpctl-patcher.timer.d/test.conf
systemctl daemon-reload; systemctl restart clp-phpctl-patcher.timer
S0=$(date +%s); wait_for 90 is_applied; ok=$?; S1=$(date +%s)
check "timer re-applied" 0 $ok
echo "    seconds: $((S1-S0))"
rm -rf /etc/systemd/system/clp-phpctl-patcher.timer.d; systemctl daemon-reload
systemctl restart clp-phpctl-patcher.timer; systemctl start clp-phpctl-patcher.path
checkg "units restored" "active active" "$(systemctl is-active clp-phpctl-patcher.path clp-phpctl-patcher.timer | tr '\n' ' ' | sed 's/ $//')"
check "timer drop-in gone" 0 "$(ls /etc/systemd/system/clp-phpctl-patcher.timer.d 2>/dev/null | wc -l)"
sleep 3

echo "### (d) changed anchors: pause, never touch, recover"
$P remove >/dev/null 2>&1; cache_purge
snapshot pristine
mutate_twig()  { sed -i 's/<li class="user-avatar">/<li class="user-avatar2">/' "$TW_F"; }
mutate_nginx() { awk '{print} /^  try_files \$uri/{print "  location /zz-dup {"; print; print "  }"}' "$VHOST" >/tmp/pt_dup && cat /tmp/pt_dup >"$VHOST"; }  # valid nginx, anchor line twice
mutate_nginx; mutate_twig
snapshot mutated
$P apply >/tmp/pt_out.txt 2>&1; rc=$?
check "both anchors bad: exit 2 (paused)" 2 $rc
check "files untouched byte for byte" 1 "$(snap_same mutated)"
check "state paused" paused "$(state)"
checkg "reason names the files" "*anchor changed in*cloudpanel.conf*" "$(reason)"
checkg "reason names twig" "*anchor changed in*header.html.twig*" "$(reason)"
$P status | sed 's/^/    status: /'
check "doctor WARN for patcher" 1 "$(clp-phpctl doctor 2>/dev/null | grep -c '^WARN  patcher ')"
clp-phpctl doctor 2>/dev/null | grep ' patcher ' | sed 's/^/    doctor: /'
check "panel /login 200" 200 "$(req none /login)"
check "nginx -t" 0 "$(nginx -t -c /home/clp/services/nginx/nginx.conf >/dev/null 2>&1; echo $?)"
login pt_admin >/dev/null; check "admin dashboard 200" 200 "$(req pt_admin /dashboard)"; check "no link added" 0 "$(page pt_admin /dashboard | nlinks)"
# nginx anchor fixed, twig frontend still bad: nginx block applied, frontend untouched, admin header patched, still paused
restore_snapshot pristine; mutate_twig; snapshot twigbad
$P apply >/dev/null 2>&1; rc=$?
check "twig-only anchor change: exit 2" 2 $rc
check "twig frontend untouched" "$(sha "$SNAP/twigbad/1")" "$(sha "$TW_F")"
check "nginx block applied" ok "$(. /workspace/src/patcher/patcher-lib.sh; pl_marker_state "$VHOST" nginx)"
check "state paused" paused "$(state)"
# nginx anchor bad, twig good: nothing at all (no link without block)
restore_snapshot pristine; mutate_nginx; snapshot ngxbad
$P apply >/dev/null 2>&1; rc=$?
check "nginx-only anchor change: exit 2" 2 $rc
check "no twig link without nginx block" 1 "$(snap_same ngxbad)"
check "state paused" paused "$(state)"
# recover: restore the real anchors, next run applies
restore_snapshot pristine; cache_purge
$P apply >/dev/null 2>&1; rc=$?
check "anchors fixed: apply exit" 0 $rc
check "state applied" applied "$(state)"
check "applied live" yes "$(is_applied && echo yes || echo no)"
check "reason cleared" "" "$(reason)"
check "files == patched snapshot" 1 "$(snap_same patched)"
login pt_admin >/dev/null; check "link back for admin" 1 "$(page pt_admin /dashboard | nlinks)"
cleanup_users
summary
