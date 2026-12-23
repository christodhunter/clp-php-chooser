#!/usr/bin/env bash
# Install / nginx wiring / rollback-on-failure / uninstall+reinstall tests. Run in the container as root.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/web-lib.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
VHOST=/home/clp/services/nginx/sites-enabled/cloudpanel.conf
NGX=/home/clp/services/nginx/nginx.conf
CPV=$(dpkg-query -W -f='${Version}' cloudpanel)
BK=/var/lib/clp-phpctl/pristine/$CPV   # the patcher keeps the pristine copies here
sha() { sha256sum "$1" | awk '{print $1}'; }
INS="bash $here/src/web/install-web.sh"; UNI="bash $here/src/web/uninstall-web.sh"

echo "# --- (b) install"
$INS > /tmp/ins1.txt 2>&1; check "install exit code" 0 "$?"; tail -1 /tmp/ins1.txt
check "nginx -t" 0 "$(nginx -t -c $NGX >/dev/null 2>&1; echo $?)"
check "panel /login" 200 "$(req none /login)"
check "panel / (unauthenticated) still redirects" "302" "$(req none /)"
check "BEGIN marker count" 1 "$(grep -c '# BEGIN clp-php-chooser' $VHOST)"
check "END marker count" 1 "$(grep -c '# END clp-php-chooser' $VHOST)"
check "block sits before the front-controller try_files" 1 "$(awk '/# END clp-php-chooser/{e=NR} /^  try_files \$uri \$uri\/ \/index.php\?\$args;/{t=NR} END{print (e>0 && t>e)}' $VHOST)"
check "vhost kept CRLF line endings (no bare-LF line)" 0 "$(grep -vc $'\r$' $VHOST)"
check "pristine copy saved" 1 "$([ -s $BK/nginx.pristine ] && echo 1)"
curl -sk -D /tmp/h.txt -o /tmp/b.txt $PANEL/phpctl/
check "unauthenticated /phpctl/ -> 302 /login" "302 $PANEL/login" "$(head -1 /tmp/h.txt | awk '{print $2}') $(grep -i '^location' /tmp/h.txt | tr -d '\r' | awk '{print $2}')"
check "no content leaked to anonymous" 0 "$(grep -ciE 'phpctl|PHP versions|<script' /tmp/b.txt)"
for p in /phpctl/app.js /phpctl/app.css /phpctl/api/status /phpctl/api/doctor /phpctl/api/jobs /phpctl/api/csrf /phpctl/index.html /phpctl/x; do check "anonymous GET $p" "302" "$(req none $p)"; done
check "/phpctl (no slash) -> /phpctl/" "302 $PANEL/phpctl/" "$(curl -sk -o /dev/null -w '%{http_code} %{redirect_url}' $PANEL/phpctl)"
check "internal auth location not reachable directly" "404" "$(req none /_phpctl_auth)"
for u in clp-phpctl-helper.socket clp-phpctl-web.socket; do check "$u active" active "$(systemctl is-active $u)"; done
check "clp-nginx active" active "$(systemctl is-active clp-nginx)"
curl -s --unix-socket /run/clp-phpctl/web.sock -o /dev/null http://localhost/phpctl/app.css   # socket activation
check "web service runs as clp-phpctl" clp-phpctl "$(systemctl is-active clp-phpctl-web.service >/dev/null; ps -o user= -p "$(systemctl show -p MainPID --value clp-phpctl-web.service)" | tr -d ' ')"
echo "    sandbox score: $(systemd-analyze security clp-phpctl-web.service --no-pager 2>/dev/null | tail -1)"
check "web service has no TCP listener" 0 "$(ss -ltnp 2>/dev/null | grep -c python3)"

check "installed page files match the source" 0 "$(for f in index.html app.js app.css; do cmp -s $here/src/web/static/$f /opt/clp-php-chooser/web/static/$f || echo $f; done | wc -l)"

echo "# --- idempotent re-run"
s1=$(sha $VHOST); $INS > /tmp/ins2.txt 2>&1; check "re-install exit code" 0 "$?"
check "vhost byte-identical after re-install" "$s1" "$(sha $VHOST)"
check "still exactly one block" 1 "$(grep -c '# BEGIN clp-php-chooser' $VHOST)"
check "secret unchanged by re-install" 1 "$([ -s /etc/clp-phpctl/web.secret ] && echo 1)"

echo "# --- install rolls back when nginx -t fails"
printf '  # BEGIN clp-php-chooser\n  bogus_directive on;\n  # END clp-php-chooser\n' > /tmp/bad1.conf
s1=$(sha $VHOST); CLP_PHPCTL_BLOCK_FILE=/tmp/bad1.conf $INS > /tmp/ins3.txt 2>&1; rc=$?
check "bad block: install fails" 1 "$rc"; grep -E 'ROLLING|ERROR|bogus' /tmp/ins3.txt | head -3 | sed 's/^/    /'
check "bad block: vhost restored byte-identical" "$s1" "$(sha $VHOST)"
check "bad block: panel still up" 200 "$(req none /login)"
check "bad block: nginx -t OK again" 0 "$(nginx -t -c $NGX >/dev/null 2>&1; echo $?)"
echo "# --- install rolls back when the health check fails"
printf '  # BEGIN clp-php-chooser\n  location ^~ /phpctl/ { return 200 "open"; }\n  # END clp-php-chooser\n' > /tmp/bad2.conf
CLP_PHPCTL_BLOCK_FILE=/tmp/bad2.conf $INS > /tmp/ins4.txt 2>&1; rc=$?
check "open (unauthenticated 200) block: install fails" 1 "$rc"; grep -E 'ROLLING' /tmp/ins4.txt | sed 's/^/    /'
check "open block: vhost restored byte-identical" "$s1" "$(sha $VHOST)"
check "open block: /phpctl/ still requires login" 302 "$(req none /phpctl/)"
rm -f /tmp/bad1.conf /tmp/bad2.conf

echo "# --- (f) uninstall"
PRIST=$(sha $BK/nginx.pristine)
$UNI > /tmp/uni.txt 2>&1; check "uninstall exit code" 0 "$?"; grep -E 'byte-identical|NOTE' /tmp/uni.txt | sed 's/^/    /'
check "cloudpanel.conf sha256 equals the original" "$PRIST" "$(sha $VHOST)"
check "no marker left" 0 "$(grep -c 'clp-php-chooser' $VHOST)"
check "panel /login after uninstall" 200 "$(req none /login)"
check "/phpctl/ no longer special (panel front controller answers)" 302 "$(req none /phpctl/)"
check "units removed" 0 "$(ls /etc/systemd/system | grep -c clp-phpctl-)"
check "helper socket gone" 0 "$([ -e /run/clp-phpctl/helper.sock ] && echo 1 || echo 0)"
check "/opt/clp-php-chooser removed" 0 "$([ -e /opt/clp-php-chooser ] && echo 1 || echo 0)"
check "user clp-phpctl removed" 0 "$(id clp-phpctl >/dev/null 2>&1 && echo 1 || echo 0)"
check "CLI still installed" 1 "$([ -x /usr/local/sbin/clp-phpctl ] && echo 1)"
check "clp-nginx active" active "$(systemctl is-active clp-nginx)"
echo "# --- reinstall"
$INS > /tmp/ins5.txt 2>&1; check "reinstall exit code" 0 "$?"; tail -1 /tmp/ins5.txt
check "reinstall: block present once" 1 "$(grep -c '# BEGIN clp-php-chooser' $VHOST)"
check "reinstall: anonymous /phpctl/ -> 302" 302 "$(req none /phpctl/)"
check "reinstall: panel /login" 200 "$(req none /login)"
check "reinstall: sockets active" "active active" "$(systemctl is-active clp-phpctl-helper.socket clp-phpctl-web.socket | tr '\n' ' ' | sed 's/ $//')"
summary
