#!/usr/bin/env bash
# (i) ONE real update attempt: apt-get install --reinstall cloudpanel (runs the package's postinst). Run in the container.
. "$(dirname "${BASH_SOURCE[0]}")/patcher-lib.sh"
$P apply --wait 30 >/dev/null 2>&1
check "start: applied" yes "$(is_applied && echo yes || echo no)"
snapshot patched
VER0=$(dpkg-query -W -f='${Version}' cloudpanel)
T0=$(date +%s)
( while :; do
    b=$(for f in "${FILES[@]}"; do [ -f "$f" ] && { grep -q 'BEGIN clp-php-chooser' "$f" && printf P || printf u; } || printf -; done)
    echo "t+$(( $(date +%s)-T0 ))s files=$b login=$(curl -sk -o /dev/null -m 3 -w '%{http_code}' $PANEL/login) nginx=$(systemctl is-active clp-nginx) fpm=$(systemctl is-active clp-php-fpm)"
    sleep 2; done ) >/tmp/pt_poll.txt 2>&1 &
POLL=$!
apt-get install --reinstall -y cloudpanel >/tmp/pt_real.txt 2>&1; rc=$?
T1=$(date +%s)
echo "apt exit=$rc after $((T1-T0))s"; tail -15 /tmp/pt_real.txt | sed 's/^/    apt: /'
wait_for 180 is_applied; ok=$?; T2=$(date +%s)
sleep 5; kill $POLL 2>/dev/null
echo "--- timeline (changes only)"; uniq -f1 /tmp/pt_poll.txt | head -60
echo "apt finished t+$((T1-T0))s, patcher applied t+$((T2-T0))s (ok=$ok)"
echo "--- patcher log"; grep -v '^$' /var/log/clp-phpctl-patcher.log | tail -12
check "dpkg --audit clean" "" "$(dpkg --audit)"
check "version after" "$VER0" "$(dpkg-query -W -f='${Version}' cloudpanel)"
check "re-applied after real update" 0 $ok
check "state" applied "$(state)"
for i in 0 1 2; do echo "  file $i same as pre-update patched snapshot: $(cmp -s "$SNAP/patched/$i" "${FILES[i]}" && echo yes || echo NO)"; done
check "panel /login 200" 200 "$(req none /login)"
check "/phpctl/ anon 302" 302 "$(req none /phpctl/)"
setup_users; check "admin sees link" 1 "$(page pt_admin /dashboard | nlinks)"; check "user no link" 0 "$(page pt_user /dashboard | nlinks)"; cleanup_users
ls -d /home/clp/htdocs/app_bak 2>/dev/null && echo "app_bak exists"
summary
