#!/usr/bin/env bash
# M1: the panel's basic auth gate applies to /phpctl/ again (no `auth_basic off` in the block), and the patcher
# upgrades the old block in place. Enables the panel's basic auth with generated credentials and disables it again.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/web-lib.sh"
BA=/home/clp/services/nginx/basic-auth
CRED=$BA/credentials
VH=/home/clp/services/nginx/sites-enabled/cloudpanel.conf
U=m1_admin; BAUSER=m1basic
cfg_state() { { find /home/clp/services/nginx -type f ! -name '*.log' -exec sha256sum {} + | sort -k2; ls -A $BA; } | sha256sum | cut -d' ' -f1; }
cleanup() { [ -f "$CRED" ] && clpctl cloudpanel:disable:basic-auth >/dev/null 2>&1; rmuser $U; }
trap cleanup EXIT
ORIG=$(cfg_state)
check "basic auth is off at the start" absent "$([ -f $CRED ] && echo present || echo absent)"

echo "# --- the block"
check "src block has no auth_basic directive" 0 "$(grep -c auth_basic /workspace/src/nginx/phpctl.block.conf)"
check "installed block (vhost) has no auth_basic off between the markers" 0 "$(sed -n '/# BEGIN clp-php-chooser/,/# END clp-php-chooser/p' $VH | grep -c 'auth_basic')"
check "installed nginx.block copy identical to src" yes "$(cmp -s /workspace/src/nginx/phpctl.block.conf /opt/clp-php-chooser/patcher/nginx.block && echo yes || echo no)"

echo "# --- upgrade path: old block (with both auth_basic off) -> new installer replaces it"
OLD=/workspace/tests/fixtures/phpctl.block.v1.conf
check "fixture is the old block (2x auth_basic off)" 2 "$(grep -c 'auth_basic off' $OLD)"
CLP_PHPCTL_BLOCK_FILE=$OLD bash /workspace/src/web/install-web.sh >/tmp/m1-old-install.out 2>&1; check "installer with the OLD block ok" 0 "$?"
check "vhost now holds the OLD block" 2 "$(sed -n '/# BEGIN clp-php-chooser/,/# END clp-php-chooser/p' $VH | grep -c 'auth_basic off')"
check "exactly one marked block" 1 "$(grep -c '# BEGIN clp-php-chooser' $VH)"
sleep 12; bash /workspace/src/web/install-web.sh >/tmp/m1-new-install.out 2>&1; check "new installer ok" 0 "$?"
check "vhost block replaced: no auth_basic off" 0 "$(sed -n '/# BEGIN clp-php-chooser/,/# END clp-php-chooser/p' $VH | grep -c 'auth_basic')"
check "still exactly one marked block / one END" "1 1" "$(grep -c '# BEGIN clp-php-chooser' $VH) $(grep -c '# END clp-php-chooser' $VH)"
check "block equals the new source block" yes "$(sed -n '/# BEGIN clp-php-chooser/,/# END clp-php-chooser/p' $VH | tr -d '\r' | diff -q - /workspace/src/nginx/phpctl.block.conf >/dev/null 2>&1 && echo yes || echo no)"
check "patcher state applied" applied "$(/usr/local/sbin/clp-phpctl-patcher status --json | sed -n 's/^{"state":"\([^"]*\)".*/\1/p')"
check "panel login 200" 200 "$(req none /login)"
check "patcher re-apply is a no-op now" "live=applied saved=applied" "$(/usr/local/sbin/clp-phpctl-patcher check)"

echo "# --- with the panel's basic auth enabled"
rmuser $U; mkuser $U admin >/dev/null; login $U >/dev/null
J=/tmp/cj_$U
check "admin session works without basic auth (/phpctl/ 200)" 200 "$(req $U /phpctl/)"
BP=$(head -c 18 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 16)Zq1
clpctl cloudpanel:enable:basic-auth --userName="$BAUSER" --password="$BP" >/dev/null 2>&1; check "basic auth enabled" 0 "$?"
check "credentials file exists" present "$([ -f $CRED ] && echo present || echo absent)"
H=(-u "$BAUSER:$BP")
c() { curl -sk -o /dev/null -w '%{http_code}' "$@"; }
check "panel itself: no credentials -> 401" 401 "$(c $PANEL/login)"
check "panel itself: credentials -> 200" 200 "$(c "${H[@]}" $PANEL/login)"
check "/phpctl/ no Authorization, valid admin cookie -> 401" 401 "$(c -b $J $PANEL/phpctl/)"
check "api/status no Authorization, valid admin cookie -> 401" 401 "$(c -b $J $PANEL/phpctl/api/status)"
check "api/csrf no Authorization, valid admin cookie -> 401" 401 "$(c -b $J $PANEL/phpctl/api/csrf)"
check "/phpctl/app.js no Authorization -> 401" 401 "$(c -b $J $PANEL/phpctl/app.js)"
check "wrong basic credentials -> 401" 401 "$(c -u "$BAUSER:wrong" -b $J $PANEL/phpctl/)"
check "no Authorization, no cookie -> not served (401 or 302)" 1 "$(case $(c $PANEL/phpctl/) in 401|302) echo 1;; *) echo 0;; esac)"
check "basic OK, no cookie -> 302" 302 "$(c "${H[@]}" $PANEL/phpctl/)"
check "basic OK, no cookie: redirect target is /login" "https://127.0.0.1:8443/login" "$(curl -sk -o /dev/null -w '%{redirect_url}' "${H[@]}" $PANEL/phpctl/)"
check "basic OK, invalid cookie -> 302" 302 "$(c "${H[@]}" -b 'cloudpanel=aaaaaaaaaaaaaaaaaaaaaaaaaaaa' $PANEL/phpctl/)"
check "basic OK, invalid cookie: API -> 302" 302 "$(c "${H[@]}" -b 'cloudpanel=aaaaaaaaaaaaaaaaaaaaaaaaaaaa' $PANEL/phpctl/api/status)"
check "basic OK + admin cookie -> 200 (auth subrequest passes without auth_basic off)" 200 "$(c "${H[@]}" -b $J $PANEL/phpctl/)"
check "basic OK + admin cookie: api/status -> 200" 200 "$(c "${H[@]}" -b $J $PANEL/phpctl/api/status)"
check "basic OK + admin cookie: api/csrf -> 200" 200 "$(c "${H[@]}" -b $J $PANEL/phpctl/api/csrf)"
check "/_phpctl_auth is not reachable from outside" 404 "$(c "${H[@]}" -b $J $PANEL/_phpctl_auth)"
TOK=$(curl -sk "${H[@]}" -b $J $PANEL/phpctl/api/csrf | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["token"])')
check "POST plan without basic credentials -> 401" 401 "$(c -b $J -X POST -H "Origin: $PANEL" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK" -d '{"version":"8.3","source":"sury"}' $PANEL/phpctl/api/plan)"
check "POST plan with basic credentials + cookie -> 200" 200 "$(c "${H[@]}" -b $J -X POST -H "Origin: $PANEL" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK" -d '{"version":"8.3","source":"sury"}' $PANEL/phpctl/api/plan)"
echo "    decision: auth_basic off is NOT needed on /_phpctl_auth (the auth subrequest passed above with basic auth enabled); it was removed there too"

echo "# --- disable again and verify the original state"
clpctl cloudpanel:disable:basic-auth >/dev/null 2>&1; check "basic auth disabled" 0 "$?"
check "credentials file gone" absent "$([ -f $CRED ] && echo present || echo absent)"
check "panel config + basic-auth dir back to the original state" "$ORIG" "$(cfg_state)"
check "panel /login 200 without credentials" 200 "$(req none /login)"
check "admin /phpctl/ 200 again" 200 "$(req $U /phpctl/)"
rmuser $U
check "no test user left" 0 "$(sqlite3 $DB "select count(*) from user where user_name in ('$U','$BAUSER')")"
summary
