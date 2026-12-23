#!/usr/bin/env bash
# Pure-logic tests (no root, no apt changes needed). Usage: tests/unit.sh
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
src=$here/../src/lib
. "$src/common.sh"; . "$src/detect.sh"
CP_PREF=$(mktemp); printf 'Package: *\nPin: origin d2xpdm4jldf31f.cloudfront.net\nPin-Priority: 1000\n' >"$CP_PREF"
pass=0; fail=0
eq() { # name expected actual
  if [ "$2" = "$3" ]; then pass=$((pass+1)); printf 'PASS  %-40s %s\n' "$1" "$3"; else fail=$((fail+1)); printf 'FAIL  %-40s expected [%s] got [%s]\n' "$1" "$2" "$3"; fi
}
F=$here/fixtures
row() { policy_parse <"$F/$1" | awk -F'\t' -v p="$2" '$1==p'; }

r=$(row policy-cloudpanel.txt php8.3-fpm)
eq "policy parse installed"    "8.3.38-1+clp-noble" "$(echo "$r" | cut -f2)"
eq "policy parse cand hosts"   "d2xpdm4jldf31f.cloudfront.net" "$(echo "$r" | cut -f4)"
eq "source cloudpanel"         cloudpanel "$(detect_source "$(echo "$r" | cut -f2)" "$(echo "$r" | cut -f5)")"
r=$(row policy-cloudpanel.txt php-common)
eq "source php-common (host)"  cloudpanel "$(detect_source "2:103+noble" "$(echo "$r" | cut -f5)")"
r=$(row policy-sury.txt php8.3-fpm)
eq "sury candidate hosts"      "packages.sury.org" "$(echo "$r" | cut -f4)"
eq "source sury"               sury "$(detect_source "$(echo "$r" | cut -f2)" "$(echo "$r" | cut -f5)")"
r=$(row policy-sury.txt php8.3-imagick)
eq "not installed"             "(none)" "$(echo "$r" | cut -f2)"
r=$(row policy-sury.txt php8.3-ghost)
eq "no candidate"              "(none)" "$(echo "$r" | cut -f3)"
r=$(row policy-distro.txt php8.3-cli)
eq "source distro (host)"      distro "$(detect_source "$(echo "$r" | cut -f2)" "$(echo "$r" | cut -f5)")"
eq "distro by version string"  distro "$(detect_source 8.3.6-0ubuntu0.24.04.14 "")"
r=$(row policy-unknown.txt php8.3-gd)
eq "source unknown"            unknown "$(detect_source "$(echo "$r" | cut -f2)" "$(echo "$r" | cut -f5)")"
eq "host match sury"           0 "$(host_matches_source packages.sury.org sury; echo $?)"
eq "host match cp"             0 "$(host_matches_source d2xpdm4jldf31f.cloudfront.net cloudpanel; echo $?)"
eq "host no match"             1 "$(host_matches_source example.com distro; echo $?)"

eq "module Zend OPcache"       opcache "$(normalize_module 'Zend OPcache')"
eq "module PDO_mysql"          pdo_mysql "$(normalize_module PDO_mysql)"
eq "suffix mysqli"             mysql "$(ext_suffix mysqli)"
eq "suffix simplexml"          xml "$(ext_suffix simplexml)"
eq "suffix imagick"            imagick "$(ext_suffix imagick)"
eq "suffix redis"              redis "$(ext_suffix redis)"
eq "builtin pcntl"             0 "$(ext_builtin pcntl; echo $?)"
eq "not builtin gd"            1 "$(ext_builtin gd; echo $?)"

eq "pool site"                 "$(printf 'test-php.local\t127.0.0.1:18001')" "$(pool_info "$F/pool-site.conf")"
tmpw=$(mktemp -d); cp "$F/pool-www.conf" "$tmpw/www.conf"
eq "pool www skipped"          "" "$(pool_info "$tmpw/www.conf")"; rm -rf "$tmpw"
eq "pool default skipped"      "" "$(pool_info /x/default.conf)"
eq "pool socket"               "$(printf 'sock.example\t/run/php/sock.example.sock')" "$(pool_info "$F/pool-socket.conf")"
eq "listen_port tcp"           18001 "$(listen_port 127.0.0.1:18001)"
eq "listen_port socket"        "" "$(listen_port /run/php/x.sock)"

eq "sim actions count"         5 "$(sim_actions <"$F/sim-install.txt" | wc -l | tr -d ' ')"
eq "json_esc quote/newline"    'a\"b\\c\nd' "$(json_esc $'a"b\\c\nd')"
eq "jbool"                     true "$(jbool 1)"
eq "valid_version 8.3"         0 "$(valid_version 8.3; echo $?)"
eq "valid_version bad"         1 "$(valid_version 83; echo $?)"
eq "is_critical 8.1"           0 "$(is_critical 8.1; echo $?)"
eq "is_critical 8.3"           1 "$(is_critical 8.3; echo $?)"
PANEL_UNIT_VERSIONS=8.1
eq "reason 8.1 (panel on 8.1)"  "The panel itself runs on it (clp-php-fpm.service); CloudPanel's clpctl command and updates use it" "$(critical_reason 8.1)"
eq "reason 8.4"                 "CloudPanel makes it the default command-line PHP (php, Composer, WP-CLI)" "$(critical_reason 8.4)"
eq "reason 8.3 empty"           "" "$(critical_reason 8.3)"
PANEL_UNIT_VERSIONS=8.4
eq "reason 8.4 both"            "The panel itself runs on it (clp-php-fpm.service); CloudPanel makes it the default command-line PHP (php, Composer, WP-CLI)" "$(critical_reason 8.4)"
eq "reason 8.1 not on panel"    "CloudPanel's clpctl command and updates use it" "$(critical_reason 8.1)"
PANEL_UNIT_VERSIONS=8.5
eq "reason 8.5 from unit"       "The panel itself runs on it (clp-php-fpm.service)" "$(critical_reason 8.5)"
rm -f "$CP_PREF"
echo "unit: $pass passed, $fail failed"
[ $fail -eq 0 ]
