#!/usr/bin/env bash
# (h) uninstall-web.sh removes everything, panel stays healthy, reinstall works. Run in the container.
. "$(dirname "${BASH_SOURCE[0]}")/patcher-lib.sh"
VER=$(dpkg-query -W -f='${Version}' cloudpanel)
bash /workspace/src/web/uninstall-web.sh >/tmp/pt_un.txt 2>&1; check "uninstall exit" 0 $?
tail -3 /tmp/pt_un.txt | sed 's/^/    /'
check "no markers in files" 0 "$(grep -c 'clp-php-chooser' "$VHOST" "$TW_F" "$TW_A" | awk -F: '{s+=$2} END{print s}')"
check "remove reported all files byte-identical to pristine" 3 "$(grep -c "byte-identical to the saved original" /tmp/pt_un.txt)"
check "units removed" 0 "$(ls /etc/systemd/system/clp-phpctl-patcher.* /etc/systemd/system/clp-phpctl-web.* 2>/dev/null | wc -l)"
check "apt hook removed" 0 "$([ -e /etc/apt/apt.conf.d/99clp-phpctl ] && echo 1 || echo 0)"
check "patcher binary removed" 0 "$([ -e /usr/local/sbin/clp-phpctl-patcher ] && echo 1 || echo 0)"
check "/opt/clp-php-chooser removed" 0 "$([ -e /opt/clp-php-chooser ] && echo 1 || echo 0)"
check "path/timer not active" 0 "$(systemctl is-active clp-phpctl-patcher.path clp-phpctl-patcher.timer 2>/dev/null | grep -c '^active')"
check "nginx -t" 0 "$(nginx -t -c /home/clp/services/nginx/nginx.conf >/dev/null 2>&1; echo $?)"
check "panel /login 200" 200 "$(req none /login)"
check "/phpctl/ now falls to panel (302 /login)" 302 "$(req none /phpctl/)"
check "systemd units healthy (no failed patcher)" 0 "$(systemctl --failed --no-legend 2>/dev/null | grep -c patcher)"
echo "### reinstall"
bash /workspace/src/web/install-web.sh >/tmp/pt_re.txt 2>&1; check "reinstall exit" 0 $?
tail -2 /tmp/pt_re.txt | sed 's/^/    /'
check "applied" applied "$(state)"
check "live applied" yes "$(is_applied && echo yes || echo no)"
checkg "units active" "active active" "$(systemctl is-active clp-phpctl-patcher.path clp-phpctl-patcher.timer | tr '\n' ' ' | sed 's/ $//')"
check "install idempotent (second run)" 0 "$(bash /workspace/src/web/install-web.sh >/dev/null 2>&1; echo $?)"
setup_users; check "admin link" 1 "$(page pt_admin /dashboard | nlinks)"; check "user no link" 0 "$(page pt_user /dashboard | nlinks)"
check "admin /phpctl/ 200" 200 "$(req pt_admin /phpctl/)"; cleanup_users
check "doctor patcher PASS" 1 "$(clp-phpctl doctor 2>/dev/null | grep -c '^PASS  patcher ')"
summary
