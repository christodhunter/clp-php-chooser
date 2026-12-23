#!/usr/bin/env bash
# Auth matrix for https://127.0.0.1:8443/phpctl/ with real panel sessions. Run in the container as root.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/web-lib.sh"
TARGET=/phpctl/api/csrf        # JSON endpoint behind the same auth_request as the page
PAGE=/phpctl/

for u in tw_admin tw_user tw_sm tw_mfa tadmin tmfa; do rmuser $u; done
ERR0=$(grep -c 'Operation not permitted' /home/clp/logs/php/error.log)
echo "# creating test users (random passwords, not printed)"
mkuser tw_admin admin; mkuser tw_user user; mkuser tw_sm site-manager; mkuser tw_mfa admin
SECRET=JBSWY3DPEHPK3PXP
sqlite3 "$DB" "update user set mfa=1, mfa_secret='$SECRET' where user_name='tw_mfa'"

# outcome NAME JAR|none PATH [curl args]: "302->/login" (denied) or the plain code
denied()  { local n=$1 j=$2 p=$3; shift 3; local out hdr body
  if [ "$j" = none ]; then out=$(curl -sk -D /tmp/h.txt -o /tmp/b.txt -w '%{http_code}' "$@" "$PANEL$p"); else out=$(curl -sk -b "/tmp/cj_$j" -D /tmp/h.txt -o /tmp/b.txt -w '%{http_code}' "$@" "$PANEL$p"); fi
  loc=$(grep -i '^location:' /tmp/h.txt | tr -d '\r' | awk '{print $2}')
  leak=no; grep -qiE 'PHP versions|clp-phpctl|"versions"|token' /tmp/b.txt && leak=YES
  check "$n" "302 $PANEL/login leak=no" "$out ${loc} leak=$leak"; }
allowed() { local n=$1 j=$2 p=$3; check "$n" 200 "$(req "$j" "$p")"; }

echo "# --- no / bad cookie"
denied "no cookie, page" none $PAGE
denied "no cookie, API" none $TARGET
denied "no cookie, POST switch" none /phpctl/api/switch -X POST -H 'Content-Type: application/json' -d '{"version":"8.3","source":"sury"}'
denied "empty cloudpanel cookie" none $TARGET -H 'Cookie: cloudpanel='
denied "too short id" none $TARGET -H 'Cookie: cloudpanel=abc123'
denied "uppercase id (invalid charset)" none $TARGET -H 'Cookie: cloudpanel=ABCDEFGHIJKLMNOPQRSTUVWXYZ'
denied "forged well-formed id (no file)" none $TARGET -H 'Cookie: cloudpanel=aaaaaaaaaaaaaaaaaaaaaaaaaa'
denied "traversal ../../etc/passwd" none $TARGET -H 'Cookie: cloudpanel=../../../../etc/passwd'
denied "traversal with padding" none $TARGET -H 'Cookie: cloudpanel=....//....//....//....//etc/passwd'
denied "encoded traversal %2e%2e%2f" none $TARGET -H 'Cookie: cloudpanel=%2e%2e%2f%2e%2e%2f%2e%2e%2fetc%2fpasswd'
denied "null byte in id" none $TARGET -H 'Cookie: cloudpanel=aaaaaaaaaaaaaaaaaaaaaaaaaa%00'
denied "300-char id" none $TARGET -H "Cookie: cloudpanel=$(head -c 300 /dev/zero | tr '\0' a)"
denied "id pointing at another file name in dir" none $TARGET -H 'Cookie: cloudpanel=../../../../../../../../proc/self/environ'

echo "# --- anonymous session (visited /login, never logged in)"
rm -f /tmp/cj_anon; curl -sk -c /tmp/cj_anon -o /dev/null $PANEL/login
denied "anonymous panel session" anon $TARGET

echo "# --- real sessions"
echo "login tw_admin: $(login tw_admin)"; echo "login tw_user: $(login tw_user)"; echo "login tw_sm: $(login tw_sm)"
ADM=$(sid_of tw_admin)
allowed "ADMIN session, page" tw_admin $PAGE
allowed "ADMIN session, API" tw_admin $TARGET
denied "ROLE_USER session" tw_user $TARGET
denied "ROLE_SITE_MANAGER session" tw_sm $TARGET
echo "    (panel sanity for the ROLE_USER session: GET / -> $(req tw_user /), admin area /admin/users as user -> $(req tw_user /admin/users))"
denied "valid admin id + duplicate cloudpanel cookie" tw_admin $TARGET -H "Cookie: cloudpanel=$ADM; cloudpanel=aaaaaaaaaaaaaaaaaaaaaaaaaa"
denied "admin id with trailing junk" none $TARGET -H "Cookie: cloudpanel=${ADM}x/../${ADM}"

echo "# --- expired and crafted session files (written as user clp, valid id format)"
mk() { install -o clp -g clp -m 600 "$1" "$SESS/sess_$2"; }
cp "$SESS/sess_$ADM" /tmp/adm.copy
mk /tmp/adm.copy expiredexpiredexpiredexpi01; touch -d '2 days ago' "$SESS/sess_expiredexpiredexpiredexpi01"
denied "EXPIRED admin session (mtime 2 days ago)" none $TARGET -H 'Cookie: cloudpanel=expiredexpiredexpiredexpi01'
mk /tmp/adm.copy freshcopyfreshcopyfreshcop1
check "control: byte-copy of a valid admin session under another id is accepted (file content is what counts)" 200 "$(req none $TARGET -H 'Cookie: cloudpanel=freshcopyfreshcopyfreshcop1')"
rm -f "$SESS/sess_freshcopyfreshcopyfreshcop1"
python3 - "$SESS/sess_$(sid_of tw_user)" <<'P'
# crafted: ROLE_USER token whose firstName contains the ROLE_ADMIN marker bytes (text-search injection)
import re,sys
raw=open(sys.argv[1],'rb').read()
inj=b'x";s:21:"\x00App\\Entity\\User\x00role";s:10:"ROLE_ADMIN";'
m=re.search(rb's:\d+:"\x00App\\Entity\\User\x00firstName";s:\d+:"Test";',raw)
new=b's:26:"\x00App\\Entity\\User\x00firstName";s:%d:"%s";'%(len(inj),inj)
raw2=raw.replace(m.group(0),new)
mm=re.search(rb'(s:14:"_security_main";s:)(\d+)(:")',raw2)
inner_start=mm.end(); old=int(mm.group(2))
delta=len(raw2)-len(raw)
raw2=raw2[:mm.start(2)]+str(old+delta).encode()+raw2[mm.end(2):]
open('/tmp/crafted1.sess','wb').write(raw2)
P
mk /tmp/crafted1.sess craftedinjection0000000001
denied "CRAFTED ROLE_USER session with ROLE_ADMIN marker bytes in firstName" none $TARGET -H 'Cookie: cloudpanel=craftedinjection0000000001'
printf '_sf2_attributes|a:1:{s:14:"_security_main";s:30:"O:3:"Foo":1:{s:4:"role";s:10:"ROLE_ADMIN";}";}' > /tmp/crafted2.sess
mk /tmp/crafted2.sess craftedgarbage0000000000002
denied "CRAFTED minimal/garbage session claiming ROLE_ADMIN" none $TARGET -H 'Cookie: cloudpanel=craftedgarbage0000000000002'
head -c 400 /dev/urandom > /tmp/crafted3.sess; mk /tmp/crafted3.sess craftedbinary000000000000003
denied "random binary session file" none $TARGET -H 'Cookie: cloudpanel=craftedbinary000000000000003'
ln -sf "$SESS/sess_$ADM" "$SESS/sess_craftedsymlink000000000004"; chown -h clp:clp "$SESS/sess_craftedsymlink000000000004"
denied "symlink to a valid admin session" none $TARGET -H 'Cookie: cloudpanel=craftedsymlink000000000004'
rm -f "$SESS"/sess_crafted* "$SESS"/sess_expired*

echo "# --- 2FA"
echo "login tw_mfa (password step): $(login tw_mfa)"
MF=$SESS/sess_$(sid_of tw_mfa)
echo "    half-logged-in session facts (redacted): _security_main present=$(grep -c _security_main "$MF") ROLE_ADMIN bytes present=$(grep -c ROLE_ADMIN "$MF") $(grep -ao 's:16:"mfaAuthenticated";b:[01]' "$MF") user.mfa=$(grep -aoP '\x00App\\Entity\\User\x00mfa";b:[01]' "$MF" | tr -d '\0' | grep -o 'b:[01]')"
echo "    panel itself for this session: GET / -> $(req tw_mfa / ) $(curl -sk -b /tmp/cj_tmfa -o /dev/null -w '' $PANEL/ ; curl -sk -b /tmp/cj_tw_mfa -o /dev/null -w '%{redirect_url}' $PANEL/)"
denied "2FA pending (password ok, code not entered)" tw_mfa $TARGET
curl -sk -b /tmp/cj_tw_mfa -c /tmp/cj_tw_mfa $PANEL/login/mfa -o /tmp/mfa.html
mtok=$(grep -o 'login_mfa\[_token\]" value="[^"]*' /tmp/mfa.html | sed 's/.*value="//')
code=$(curl -sk -b /tmp/cj_tw_mfa -c /tmp/cj_tw_mfa -o /dev/null -w '%{http_code} %{redirect_url}' --data-urlencode "login_mfa[mfaCode]=000000" --data-urlencode "login_mfa[_token]=$mtok" $PANEL/login/mfa)
echo "    wrong 2FA code -> $code"
denied "2FA pending after WRONG code" tw_mfa $TARGET
curl -sk -b /tmp/cj_tw_mfa -c /tmp/cj_tw_mfa $PANEL/login/mfa -o /tmp/mfa.html
mtok=$(grep -o 'login_mfa\[_token\]" value="[^"]*' /tmp/mfa.html | sed 's/.*value="//')
code=$(curl -sk -b /tmp/cj_tw_mfa -c /tmp/cj_tw_mfa -o /dev/null -w '%{http_code} %{redirect_url}' --data-urlencode "login_mfa[mfaCode]=$(totp $SECRET)" --data-urlencode "login_mfa[_token]=$mtok" $PANEL/login/mfa)
echo "    correct 2FA code -> $code"
echo "    full session facts: $(grep -ao 's:16:"mfaAuthenticated";b:[01]' "$MF")"
allowed "2FA completed (mfaAuthenticated=true)" tw_mfa $TARGET

echo "# --- logout invalidates"
curl -sk -b /tmp/cj_tw_admin -c /tmp/cj_tw_admin -o /dev/null $PANEL/logout
denied "admin after logout (old cookie replayed)" none $TARGET -H "Cookie: cloudpanel=$ADM"

echo "# --- the panel keeps working after all of the above (pool contamination check)"
for i in 1 2 3 4 5 6; do req none /login >/dev/null; done
check "panel /login after auth hammering" 200 "$(req none /login)"
login tw_admin >/dev/null; check "admin / still renders" 200 "$(req tw_admin /)"
check "no new 'Operation not permitted' in the panel PHP error log" 0 "$(( $(grep -c 'Operation not permitted' /home/clp/logs/php/error.log) - ERR0 ))"

for u in tw_admin tw_user tw_sm tw_mfa; do rmuser $u; done
echo "users left: $(sqlite3 $DB "select group_concat(user_name) from user")"
summary
