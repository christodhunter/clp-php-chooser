#!/usr/bin/env bash
# Pure-logic tests for src/patcher/patcher-lib.sh (fixtures built in a temp dir). Run in the container.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/web-lib.sh"
. "$here/../src/patcher/patcher-lib.sh"
TWB="$here/../src/patcher/twig.block"; NGB="$here/../src/nginx/phpctl.block.conf"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
NA='  try_files $uri $uri/ /index.php?$args;'; TA='        <li class="user-avatar">'

printf 'server {\n  listen 8443;\n%s\n  location / {}\n}\n' "$NA" >"$T/ngx.lf"
sed 's/$/\r/' "$T/ngx.lf" >"$T/ngx.crlf"
printf '<ul>\n  <li>a</li>\n%s\n  x\n</ul>\n</header>' "$TA" >"$T/tw.nonl"        # no trailing newline, like the real header
printf 'a\n%s\nb\n%s\n' "$NA" "$NA" >"$T/ngx.dup"
printf 'a\nb\n' >"$T/ngx.none"

check anchor_count_lf 1 "$(pl_count_anchor "$T/ngx.lf" "$NA")"
check anchor_count_crlf 1 "$(pl_count_anchor "$T/ngx.crlf" "$NA")"
check anchor_count_dup 2 "$(pl_count_anchor "$T/ngx.dup" "$NA")"
check anchor_count_none 0 "$(pl_count_anchor "$T/ngx.none" "$NA")"
check anchor_count_twig 1 "$(pl_count_anchor "$T/tw.nonl" "$TA")"
check anchor_substring_not_matched 0 "$(printf 'x  try_files $uri $uri/ /index.php?$args; # c\n' >"$T/s"; pl_count_anchor "$T/s" "$NA")"

for f in ngx.lf ngx.crlf; do
  pl_insert "$T/$f" nginx "$NA" "$NGB" >"$T/$f.p"
  check "insert_$f markers" ok "$(pl_marker_state "$T/$f.p" nginx)"
  check "insert_$f anchor_still_once" 1 "$(pl_count_anchor "$T/$f.p" "$NA")"
  pl_strip "$T/$f.p" nginx >"$T/$f.s"
  check "roundtrip_$f identical" "$(pl_sha "$T/$f")" "$(pl_sha "$T/$f.s")"
  pl_strip "$T/$f.p" nginx >"$T/x"; pl_insert "$T/x" nginx "$NA" "$NGB" >"$T/$f.p2"
  check "idempotent_$f (strip+insert == patched)" "$(pl_sha "$T/$f.p")" "$(pl_sha "$T/$f.p2")"
done
check crlf_block_lines_have_cr 0 "$(grep -vc $'\r$' "$T/ngx.crlf.p")"
check lf_block_has_no_cr 0 "$(grep -c $'\r' "$T/ngx.lf.p")"

pl_insert "$T/tw.nonl" twig "$TA" "$TWB" >"$T/tw.p"
check twig_markers ok "$(pl_marker_state "$T/tw.p" twig)"
check twig_no_trailing_nl_kept 0 "$(pl_endsnl "$T/tw.p")"
pl_strip "$T/tw.p" twig >"$T/tw.s"
check twig_roundtrip_identical "$(pl_sha "$T/tw.nonl")" "$(pl_sha "$T/tw.s")"
check twig_block_has_admin_guard 1 "$(grep -c "is_granted('ROLE_ADMIN')" "$TWB")"
check twig_block_href 1 "$(grep -c 'href="/phpctl/"' "$TWB")"
check twig_block_no_script_or_external 0 "$(grep -ciE '<script|https?://[^"]*(js|css)|src=' "$TWB")"
check twig_if_endif_balanced "$(grep -o '{% if' "$TWB" | wc -l)" "$(grep -o '{% endif' "$TWB" | wc -l)"
check strip_without_block_is_identity "$(pl_sha "$T/ngx.lf")" "$(pl_sha <(pl_strip "$T/ngx.lf" nginx))"

# corrupt marker states are detected, never stripped blindly
printf 'a\n# BEGIN clp-php-chooser\nb\n' >"$T/c1"; check corrupt_unterminated corrupt "$(pl_marker_state "$T/c1" nginx)"
printf 'a\n# END clp-php-chooser\n# BEGIN clp-php-chooser\n' >"$T/c2"; check corrupt_reversed corrupt "$(pl_marker_state "$T/c2" nginx)"
cat "$T/ngx.lf.p" "$T/ngx.lf.p" >"$T/c3"; check corrupt_double_block corrupt "$(pl_marker_state "$T/c3" nginx)"
check marker_none none "$(pl_marker_state "$T/ngx.lf" nginx)"

# an older block version is replaced, not duplicated
sed 's/Do not edit/Do NOT edit/' "$T/ngx.lf.p" >"$T/old"
pl_strip "$T/old" nginx >"$T/old.b"; pl_insert "$T/old.b" nginx "$NA" "$NGB" >"$T/old.n"
check old_block_replaced "$(pl_sha "$T/ngx.lf.p")" "$(pl_sha "$T/old.n")"
# hash bookkeeping: pristine sha is the sha of the stripped file whether or not the block is present
check pristine_sha_stable "$(pl_sha "$T/ngx.crlf")" "$(pl_sha <(pl_strip "$T/ngx.crlf.p" nginx))"
check json_escape '{\"a\"\\' "$(pl_json_esc '{"a"\')"
summary
