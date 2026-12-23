#!/usr/bin/env bash
# (b) link visibility after install-web.sh; (h) remove / re-apply / uninstall / reinstall. Run in the container.
. "$(dirname "${BASH_SOURCE[0]}")/patcher-lib.sh"
SRC=/workspace/src
echo "### install state"
is_applied && r=yes || r=no; check "patcher live=applied" yes $r
check "saved state" applied "$(state)"
check "nginx -t" 0 "$(nginx -t -c /home/clp/services/nginx/nginx.conf >/dev/null 2>&1; echo $?)"
checkg "units active" "active active" "$(systemctl is-active clp-phpctl-patcher.path clp-phpctl-patcher.timer | tr '\n' ' ' | sed 's/ $//')"
check "apt hook present" 1 "$([ -f /etc/apt/apt.conf.d/99clp-phpctl ] && echo 1 || echo 0)"

echo "### link visibility (admin vs non-admin)"
setup_users
check "admin /dashboard 200" 200 "$(req pt_admin /dashboard)"
check "admin /settings 200" 200 "$(req pt_admin /settings)"
check "admin: link on /settings" 1 "$(page pt_admin /settings | nlinks)"
check "user: no link on /settings" 0 "$(page pt_user /settings | nlinks)"
check "admin: link on /dashboard" 1 "$(page pt_admin /dashboard | nlinks)"
check "admin: link on dashboard" 1 "$(page pt_admin / | nlinks)"
check "admin: PHP Sources (title + text)" 2 "$(page pt_admin /dashboard | grep -c 'PHP Sources')"
check "admin: link on admin area (/admin/users)" 1 "$(page pt_admin /admin/users | nlinks)"
check "admin: /dashboard 200" 200 "$(req pt_admin /dashboard)"
check "admin: /admin/users 200" 200 "$(req pt_admin /admin/users)"
check "user: /dashboard 200" 200 "$(req pt_user /dashboard)"
check "user: no link on /dashboard" 0 "$(page pt_user /dashboard | nlinks)"
check "user: no 'PHP Sources' text" 0 "$(page pt_user /dashboard | grep -c 'PHP Sources')"
check "user: no link on dashboard" 0 "$(page pt_user / | nlinks)"
check "user: /phpctl/ not served (302 to login)" 302 "$(req pt_user /phpctl/)"
check "anon: /phpctl/ 302" 302 "$(req none /phpctl/)"
check "admin: /phpctl/ 200" 200 "$(req pt_admin /phpctl/)"
checkg "admin: /phpctl/ is the add-on page" "*PHP*" "$(page pt_admin /phpctl/ | head -c 2000)"
check "admin: /phpctl/api/status 200" 200 "$(req pt_admin /phpctl/api/status)"
check "anon /login 200" 200 "$(req none /login)"
page pt_admin /dashboard | grep -B3 -A6 'href="/phpctl/"' | sed 's/^/    html: /' | cut -c1-150 | head -12

echo "### (h) remove -> pristine hashes -> re-apply"
VER=$(dpkg-query -W -f='${Version}' cloudpanel)
$P remove >/tmp/pt_rm.txt 2>&1; check "remove exit" 0 $?
check "state unpatched" unpatched "$(state)"
i=0; for n in nginx twig-frontend twig-admin; do
  check "pristine sha == file ($n)" "$(sha /var/lib/clp-phpctl/pristine/$VER/$n.pristine)" "$(sha "${FILES[i]}")"; i=$((i+1)); done
check "no marker left" 0 "$(grep -c 'clp-php-chooser' "$VHOST" "$TW_F" "$TW_A" | awk -F: '{s+=$2} END{print s}')"
check "panel /login 200 after remove" 200 "$(req none /login)"
login pt_admin >/dev/null
check "admin: no link after remove" 0 "$(page pt_admin /dashboard | nlinks)"
check "admin: /dashboard 200 after remove" 200 "$(req pt_admin /dashboard)"
$P apply --wait 30 >/tmp/pt_ap.txt 2>&1; check "re-apply exit" 0 $?
is_applied && r=yes || r=no; check "re-applied live" yes $r
login pt_admin >/dev/null
check "admin: link after re-apply" 1 "$(page pt_admin /dashboard | nlinks)"
cleanup_users
summary
