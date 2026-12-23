#!/usr/bin/env bash
# Integration tests; run INSIDE the CloudPanel test container (root), starting from the
# clean baseline (all CloudPanel builds):  docker exec clp-test bash /workspace/tests/integration.sh
# Uses CLP=/workspace/src/clp-phpctl unless CLP is set (e.g. CLP=/usr/local/sbin/clp-phpctl).
set -uo pipefail
CLP=${CLP:-/workspace/src/clp-phpctl}
. "$(dirname "${BASH_SOURCE[0]}")/testmode.sh"; testmode_on     # test hooks only work while the marker exists (L8)
SITE='curl -sk --resolve test-php.local:443:127.0.0.1 https://test-php.local/'
pass=0; fail=0; ROWS=()
out=""; rc=0
run() { out=$("$@" 2>&1); rc=$?; printf '\n$ %s   (rc=%s)\n%s\n' "$*" "$rc" "$out"; }
row() { # name expected actual   (expected is a glob pattern)
  local res=FAIL
  # shellcheck disable=SC2053
  if [[ $3 == $2 ]]; then res=PASS; pass=$((pass+1)); else fail=$((fail+1)); fi
  ROWS+=("$res | $1 | $2 | $3")
  printf '[%s] %s: expected [%s] actual [%s]\n' "$res" "$1" "$2" "$3"
}
src_of() { "$CLP" status --json | python3 -c 'import json,sys
for v in json.load(sys.stdin)["versions"]:
    if v["version"]=="'"$1"'": print(v["source"])'; }
pkgv() { dpkg-query -W -f '${Version}' "php$1-fpm"; }
jq_() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }
site_info() { $SITE | tr '\n' ' '; }

echo "### 1. static"
bad=0; for f in /workspace/src/clp-phpctl /workspace/src/install.sh /workspace/src/lib/*.sh /workspace/tests/*.sh; do bash -n "$f" || bad=1; done
row "bash -n all scripts" 0 "$bad"
run bash /workspace/tests/unit.sh; row "unit tests (fixtures)" 0 "$rc"
run bash /workspace/src/install.sh; row "install.sh" 0 "$rc"
cmp -s /workspace/src/clp-phpctl /usr/local/sbin/clp-phpctl && row "installed copy identical" yes yes || row "installed copy identical" yes no

echo "### 2. baseline"
run "$CLP" status; row "status exit code" 0 "$rc"
run "$CLP" status --json; row "status --json valid" 10 "$(printf '%s' "$out" | jq_ 'len(d["versions"])')"
row "8.3 source cloudpanel" cloudpanel "$(src_of 8.3)"
run "$CLP" doctor; row "doctor on clean baseline" 0 "$rc"
run "$CLP" doctor --json; row "doctor --json result" PASS "$(printf '%s' "$out" | jq_ 'd["result"]')"
row "site before: 8.3.38 / 57 ext" "*PHPVER=8.3.38*EXTENSIONS=57*" "$(site_info)"
before_ver=$(pkgv 8.3)

echo "### 3. dry-run changes nothing"
run "$CLP" switch 8.3 sury --dry-run; row "dry-run exit" 0 "$rc"
row "dry-run: no pin file" none "$([ -e /etc/apt/preferences.d/10-clp-phpctl-8.3.pref ] && echo present || echo none)"
row "dry-run: build unchanged" "$before_ver" "$(pkgv 8.3)"
run "$CLP" switch 8.3 sury --dry-run --json; row "dry-run --json" true "$(printf '%s' "$out" | jq_ 'str(d["dry_run"]).lower()')"

echo "### 4. refusals and guards"
run "$CLP" switch 8.1 sury --yes; row "8.1 refused" 2 "$rc"; row "8.1 refusal text" "*CloudPanel itself*" "$out"
run "$CLP" switch 8.4 sury --yes; row "8.4 refused" 2 "$rc"
row "8.4 untouched" cloudpanel "$(src_of 8.4)"
run "$CLP" switch 8.3 bogus; row "bad source -> usage" 3 "$rc"
run su -s /bin/bash nobody -c "$CLP status"; row "non-root refused" 4 "$rc"
mkdir -p /run/clp-phpctl-locks; chmod 700 /run/clp-phpctl-locks
(flock /run/clp-phpctl-locks/clp-phpctl.lock sleep 25) & sleep 1
run "$CLP" switch 8.3 sury --dry-run; row "second mutating command hits lock" 5 "$rc"
wait
run env CLP_PHPCTL_TEST_MISSING_EXT=redis "$CLP" switch 8.3 sury --dry-run; row "missing extension aborts" 1 "$rc"; row "missing ext lists redis" "*redis*" "$out"
run env CLP_PHPCTL_TEST_MISSING_EXT=redis "$CLP" switch 8.3 sury --dry-run --allow-missing-ext=redis; row "--allow-missing-ext continues" 0 "$rc"
run "$CLP" switch 8.3 cloudpanel --yes; row "switch to current source = no-op" 0 "$rc"; row "no-op text" "*nothing to do*" "$out"
run "$CLP" rollback 8.3; row "rollback with no saved state" 2 "$rc"

echo "### 5. version without a site (8.2): cloudpanel -> sury -> cloudpanel"
run "$CLP" switch 8.2 sury --yes; row "8.2 -> sury" 0 "$rc"
row "8.2 source sury" sury "$(src_of 8.2)"
run "$CLP" doctor; row "doctor after 8.2 switch" 0 "$rc"
run "$CLP" switch 8.2 cloudpanel --yes; row "8.2 -> cloudpanel" 0 "$rc"
row "8.2 source cloudpanel" cloudpanel "$(src_of 8.2)"
row "8.2 pin removed" none "$([ -e /etc/apt/preferences.d/10-clp-phpctl-8.2.pref ] && echo present || echo none)"
run "$CLP" doctor; row "doctor after 8.2 back" 0 "$rc"

echo "### 6. induced failure after install begins -> auto rollback"
run env CLP_PHPCTL_TEST_FAIL_AFTER_INSTALL=1 "$CLP" switch 8.3 sury --yes
row "failure exit code" 1 "$rc"; row "mentions rollback" "*rolled back*" "$out"
row "8.3 back on cloudpanel" cloudpanel "$(src_of 8.3)"
row "8.3 build restored" "$before_ver" "$(pkgv 8.3)"
row "no pin left" none "$([ -e /etc/apt/preferences.d/10-clp-phpctl-8.3.pref ] && echo present || echo none)"
row "site works after auto-rollback" "*PHPVER=8.3.38*EXTENSIONS=57*" "$(site_info)"
run "$CLP" doctor; row "doctor after auto-rollback" 0 "$rc"

echo "### 7. real swap 8.3 -> sury"
md5_pool_before=$(md5sum /etc/php/8.3/fpm/pool.d/test-php.local.conf | cut -d' ' -f1)
run "$CLP" switch 8.3 sury --yes; row "switch 8.3 sury" 0 "$rc"
row "8.3 source sury" sury "$(src_of 8.3)"
row "site after: 8.3.38 / 59 ext" "*PHPVER=8.3.38*EXTENSIONS=59*" "$(site_info)"
row "site output has no warnings" "" "$($SITE | grep -Ei 'warning|notice|deprecated|unable' || true)"
row "pool file unchanged" "$md5_pool_before" "$(md5sum /etc/php/8.3/fpm/pool.d/test-php.local.conf | cut -d' ' -f1)"
ini=/etc/php/8.3/fpm/php.ini
row "memory_limit 768M" 768M "$(sed -n 's/^memory_limit *= *//p' $ini)"
row "upload_max_filesize 100M" 100M "$(sed -n 's/^upload_max_filesize *= *//p' $ini)"
row "date.timezone Europe/Berlin" Europe/Berlin "$(sed -n 's/^date.timezone *= *//p' $ini)"
row "php -m clean" "" "$(php8.3 -m 2>&1 >/dev/null)"
row "php-fpm8.3 -t no warnings" "" "$(php-fpm8.3 -t 2>&1 | grep -Ei 'unable|already|warn' || true)"
row "imagick redis memcached loaded" 3 "$(php8.3 -m | grep -ciE '^(imagick|redis|memcached)$')"
row "upgrade sim does not flip php8.3" "" "$(apt-get -s upgrade | grep -E '^Inst php8\.3' || true)"
row "php-common still CloudPanel" "*+noble" "$(dpkg-query -W -f '${Version}' php-common)"
row "CloudPanel pin file hash" OK "$(sha256sum -c /var/lib/clp-phpctl/cloudpanel-pref.sha256 >/dev/null 2>&1 && echo OK || echo CHANGED)"
row "other versions untouched (8.0)" cloudpanel "$(src_of 8.0)"
run "$CLP" doctor; row "doctor after switch" 0 "$rc"
run "$CLP" status; row "status after switch" "*sury*pin:yes*" "$(printf '%s' "$out" | grep '^8.3')"
run "$CLP" switch 8.3 sury --yes; row "repeat switch is a no-op" 0 "$rc"; row "repeat text" "*nothing to do*" "$out"

echo "### 8. rollback"
run "$CLP" rollback 8.3; row "rollback exit" 0 "$rc"
row "8.3 source cloudpanel" cloudpanel "$(src_of 8.3)"
row "8.3 exact build restored" "$before_ver" "$(pkgv 8.3)"
row "pin removed" none "$([ -e /etc/apt/preferences.d/10-clp-phpctl-8.3.pref ] && echo present || echo none)"
row "site after rollback: 57 ext" "*PHPVER=8.3.38*EXTENSIONS=57*" "$(site_info)"
row "memory_limit 768M after rollback" 768M "$(sed -n 's/^memory_limit *= *//p' $ini)"
row "pool file unchanged" "$md5_pool_before" "$(md5sum /etc/php/8.3/fpm/pool.d/test-php.local.conf | cut -d' ' -f1)"
run "$CLP" doctor; row "doctor after rollback" 0 "$rc"

echo "### 9. final: switch 8.3 sury again (left in place)"
run "$CLP" switch 8.3 sury --yes --json; row "final switch --json ok" true "$(printf '%s' "$out" | jq_ 'str(d["ok"]).lower()')"
row "8.3 source sury" sury "$(src_of 8.3)"
row "site final: 59 ext" "*PHPVER=8.3.38*EXTENSIONS=59*" "$(site_info)"
run "$CLP" doctor; row "final doctor" 0 "$rc"
row "8.2 on cloudpanel" cloudpanel "$(src_of 8.2)"

echo
echo "================ RESULTS ================"
printf '%s\n' "RESULT | TEST | EXPECTED | ACTUAL" "${ROWS[@]}"
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
