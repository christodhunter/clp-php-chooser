#!/usr/bin/env bash
# PHP 8.5: modules built into the core (opcache, lexbor, uri) are not "missing extensions"; the distro message names
# what the distro really ships; the status JSON marks unavailable sources. Ends with a REAL switch of 8.5 to Sury and
# back (8.5 is neither panel-critical nor in use by the panel). Needs the network for Sury.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/security-lib.sh"
LIB=/usr/local/lib/clp-phpctl
( . $LIB/common.sh; . $LIB/detect.sh
  p=0; f=0
  t() { if [ "$2" = "$3" ]; then p=$((p+1)); echo "PASS | $1 | $2 | $3"; else f=$((f+1)); echo "FAIL | $1 | $2 | $3"; fi; }
  echo "# --- ext_builtin_in (version table)"
  t "8.5 opcache builtin" 0 "$(ext_builtin_in 8.5 opcache; echo $?)"
  t "8.5 lexbor builtin" 0 "$(ext_builtin_in 8.5 lexbor; echo $?)"
  t "8.5 uri builtin" 0 "$(ext_builtin_in 8.5 uri; echo $?)"
  t "8.6 opcache builtin (>= 8.5)" 0 "$(ext_builtin_in 8.6 opcache; echo $?)"
  t "9.0 uri builtin" 0 "$(ext_builtin_in 9.0 uri; echo $?)"
  t "8.10 compares as a version, not a string" 0 "$(ext_builtin_in 8.10 opcache; echo $?)"
  t "8.4 opcache has a package" 1 "$(ext_builtin_in 8.4 opcache; echo $?)"
  t "8.3 opcache has a package" 1 "$(ext_builtin_in 8.3 opcache; echo $?)"
  t "8.4 uri is not builtin" 1 "$(ext_builtin_in 8.4 uri; echo $?)"
  t "8.5 gd still needs a package" 1 "$(ext_builtin_in 8.5 gd; echo $?)"
  t "8.5 redis still needs a package" 1 "$(ext_builtin_in 8.5 redis; echo $?)"
  t "always-builtin module on 8.3" 0 "$(ext_builtin_in 8.3 pcntl; echo $?)"
  t "ver_ge 8.5 8.5" 0 "$(ver_ge 8.5 8.5; echo $?)"
  t "ver_ge 8.4 8.5" 1 "$(ver_ge 8.4 8.5; echo $?)"
  echo "unit: passed=$p failed=$f"; [ $f -eq 0 ] ) | tee /tmp/builtin-unit.out
UP=$(sed -n 's/^unit: passed=\([0-9]*\) failed=\([0-9]*\)/\1 \2/p' /tmp/builtin-unit.out)
PASS=$((PASS + ${UP% *})); FAIL=$((FAIL + ${UP#* }))
grep -v '^unit:' /tmp/builtin-unit.out >/dev/null

echo "# --- plan for 8.5 on Sury: no false 'missing extensions'"
PJ=$("$CLP" switch 8.5 sury --dry-run --json 2>&1); rc=$?
check "plan exit code" 0 "$rc"
check "plan ok" True "$(echo "$PJ" | python3 -c 'import sys,json; print(json.load(sys.stdin)["ok"])')"
checkg "plan does not mention missing extensions" "*dry run OK*" "$(echo "$PJ" | jsonget message)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
"$CLP" switch 8.5 sury --dry-run >$T/plan.txt 2>&1
for m in opcache lexbor uri; do checkg "mapping line: $m builtin" "*$m*builtin (part of the PHP core since 8.5)*" "$(grep -E "^ *$m\s" $T/plan.txt)"; done
check "no php8.5-opcache / -lexbor / -uri package asked for" 0 "$(grep -E 'php8.5-(opcache|lexbor|uri)' $T/plan.txt | wc -l)"
check "none of them is a real package in Sury/CloudPanel" 0 "$(apt-cache pkgnames php8.5- | grep -cE '^php8.5-(opcache|lexbor|uri)$')"
echo "# --- the allow-list and forced-missing still work"
CLP_PHPCTL_TEST_MISSING_EXT=lexbor "$CLP" switch 8.5 sury --dry-run >$T/forced.txt 2>&1; check "forced missing module still refuses" 1 "$?"
checkg "refusal names it" "*extensions without an equivalent in sury: lexbor*" "$(cat $T/forced.txt)"
CLP_PHPCTL_TEST_MISSING_EXT=lexbor "$CLP" switch 8.5 sury --dry-run --allow-missing-ext=lexbor >/dev/null 2>&1; check "and --allow-missing-ext lets it through" 0 "$?"
echo "# --- distro: clear message and unavailable markers"
CN=$(. /etc/os-release; echo "${VERSION_CODENAME:-}"); NM=$(. /etc/os-release; echo "$NAME")
DV=$("$CLP" switch 8.5 distro --dry-run --json 2>&1); check "distro plan refused (exit 1)" "False" "$(echo "$DV" | python3 -c 'import sys,json; print(json.load(sys.stdin)["ok"])')"
checkg "message names the codename and what the distro ships" "$NM $CN ships php 8.3 only; no php8.5 in distro repos" "$(echo "$DV" | jsonget message)"
check "no leftover pin or sury list change from the refusal" absent "$(file_state /etc/apt/preferences.d/10-clp-phpctl-8.5.pref)"
check "status: 8.5 distro unavailable with reason" "yes" "$("$CLP" status --json | python3 -c 'import sys,json; v=[x for x in json.load(sys.stdin)["versions"] if x["version"]=="8.5"][0]; print("yes" if "no php8.5 in distro repos" in v["unavailable"].get("distro","") and "sury" not in v["unavailable"] else "no")')"
check "status: 8.3 distro is available" "{}" "$("$CLP" status --json | python3 -c 'import sys,json; v=[x for x in json.load(sys.stdin)["versions"] if x["version"]=="8.3"][0]; print(json.dumps(v["unavailable"]))')"
check "helper/web status carries the same field" yes "$(helper_call '{"action":"status","args":{}}' | python3 -c 'import sys,json; d=json.load(sys.stdin)["data"]["versions"]; print("yes" if all("unavailable" in v for v in d) else "no")')"
check "web page marks unavailable options" 2 "$(grep -c 'unav\[s\]' /workspace/src/web/static/app.js)"
checkg "web plan shows the same reason" "*no php8.5 in distro repos*" "$(helper_call '{"action":"plan","args":{"version":"8.5","source":"distro"}}' | jsonget data.message)"

echo "# --- REAL switch 8.5 -> sury -> rollback"
before=$(/usr/bin/php8.5 -m | sort); BV=$(dpkg-query -W -f '${Version}' php8.5-fpm)
[ "$("$CLP" status --json | python3 -c 'import sys,json; print([x for x in json.load(sys.stdin)["versions"] if x["version"]=="8.5"][0]["source"])')" = cloudpanel ] || echo "WARN: 8.5 did not start on cloudpanel"
out=$(timeout 900 "$CLP" switch 8.5 sury --yes 2>&1); check "switch 8.5 sury" 0 "$?"
checkg "switch reports success" "*php8.5 now uses sury*" "$out"
after=$(/usr/bin/php8.5 -m | sort)
for m in lexbor uri; do check "php8.5 -m (Sury) lists $m" 1 "$(printf '%s\n' "$after" | grep -ci "^$m$")"; done
check "php8.5 -m (Sury) lists Zend OPcache" yes "$(printf '%s\n' "$after" | grep -q '^Zend OPcache$' && echo yes || echo no)"
check "every module of the CloudPanel build is still loaded" "" "$(comm -23 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | tr '\n' ' ')"
echo "    modules only on Sury: $(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | tr '\n' ' ')"
check "php8.5-fpm active" active "$(systemctl is-active php8.5-fpm)"
check "8.5 source is sury" sury "$("$CLP" status --json | python3 -c 'import sys,json; print([x for x in json.load(sys.stdin)["versions"] if x["version"]=="8.5"][0]["source"])')"
check "panel answers" 200 "$(curl -sk -o /dev/null -w '%{http_code}' $PANEL/login)"
check "doctor PASS on Sury 8.5" PASS "$("$CLP" doctor --json | jsonget result)"
out=$(timeout 900 "$CLP" rollback 8.5 2>&1); check "rollback 8.5" 0 "$?"
check "CloudPanel build restored exactly" "$BV" "$(dpkg-query -W -f '${Version}' php8.5-fpm)"
check "module list identical to before" yes "$([ "$(/usr/bin/php8.5 -m | sort)" = "$before" ] && echo yes || echo no)"
check "panel answers after rollback" 200 "$(curl -sk -o /dev/null -w '%{http_code}' $PANEL/login)"
check "doctor PASS after rollback" PASS "$("$CLP" doctor --json | jsonget result)"
check "no pin, no journal left" "absent absent" "$(file_state /etc/apt/preferences.d/10-clp-phpctl-8.5.pref) $(file_state $ST/8.5/pending.json)"
summary
