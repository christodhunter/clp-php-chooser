#!/usr/bin/env bash
# Shared helpers for tests/web-*.sh (run inside the clp-test container as root).
# Passwords are generated, kept in /root/.webtest/<user>.pw (0600) and never printed.
. "$(dirname "${BASH_SOURCE[0]}")/testmode.sh"; testmode_on     # test hooks only work while the marker exists (L8)
PANEL=https://127.0.0.1:8443
SESS=/home/clp/htdocs/app/files/var/sessions
DB=/home/clp/htdocs/app/data/db.sq3
WT=/root/.webtest
mkdir -p "$WT"; chmod 700 "$WT"
PASS=0; FAIL=0
RESULTS=()

# check NAME EXPECTED ACTUAL        exact match
# checkg NAME GLOB ACTUAL           glob match
check()  { local n=$1 e=$2 a=$3; if [ "$e" = "$a" ]; then PASS=$((PASS+1)); echo "PASS | $n | $e | $a"; else FAIL=$((FAIL+1)); echo "FAIL | $n | $e | $a"; fi; }
checkg() { local n=$1 e=$2 a=$3; # shellcheck disable=SC2254
  case $a in $e) PASS=$((PASS+1)); echo "PASS | $n | $e | ${a:0:120}" ;; *) FAIL=$((FAIL+1)); echo "FAIL | $n | $e | ${a:0:120}" ;; esac; }
summary() { echo "passed=$PASS failed=$FAIL"; [ "$FAIL" -eq 0 ]; }

mkuser() { # name role   (admin|user|site-manager)
  local n=$1 role=$2 pw
  pw=$(head -c 24 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 18)Qz9
  printf '%s' "$pw" > "$WT/$n.pw"; chmod 600 "$WT/$n.pw"
  local extra=""
  [ "$role" = user ] && extra="--sites=test-php.local"
  [ "$role" = site-manager ] && extra="--sites=test-php.local"
  clpctl user:add --userName="$n" --email="$n@example.test" --firstName=Test --lastName=Probe --password="$pw" --role="$role" --timezone=UTC $extra 2>&1 | grep -v '^$' | sed 's/^/    clpctl: /'
}
rmuser() { clpctl user:delete --userName="$1" --force >/dev/null 2>&1 || sqlite3 "$DB" "delete from user where user_name='$1'"; rm -f "$WT/$1.pw" "/tmp/cj_$1"; }

csrf_from() { grep -o 'name="[^"]*_token[^"]*" value="[^"]*' "$1" | head -1 | sed 's/.*value="//'; }

# login NAME  -> HTTP status of the POST, sets cookie jar /tmp/cj_NAME
login() {
  local n=$1 J=/tmp/cj_$1 tok
  rm -f "$J"
  curl -sk -c "$J" "$PANEL/login" -o /tmp/login.html
  tok=$(csrf_from /tmp/login.html)
  curl -sk -b "$J" -c "$J" -o /dev/null -w '%{http_code} %{redirect_url}' \
    --data-urlencode "userName=$n" --data-urlencode "password=$(cat "$WT/$n.pw")" --data-urlencode "_csrf_token=$tok" "$PANEL/login"
}
sid_of() { awk '$6=="cloudpanel"{print $7}' "/tmp/cj_$1"; }
req() { # NAME-of-jar|none  path [curl args]  -> status code
  local j=$1 p=$2; shift 2
  if [ "$j" = none ]; then curl -sk -o /dev/null -w '%{http_code}' "$@" "$PANEL$p"; else curl -sk -b "/tmp/cj_$j" -o /dev/null -w '%{http_code}' "$@" "$PANEL$p"; fi
}
totp() { python3 - "$1" "${2:-0}" <<'P'
import base64,hmac,hashlib,struct,sys,time
k=base64.b32decode(sys.argv[1].upper()+"="*((8-len(sys.argv[1])%8)%8))
c=int(time.time()//30)+int(sys.argv[2])
h=hmac.new(k,struct.pack(">Q",c),hashlib.sha1).digest()
o=h[-1]&15
print("%06d"%((struct.unpack(">I",h[o:o+4])[0]&0x7fffffff)%1000000))
P
}
