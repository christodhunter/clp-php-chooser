#!/usr/bin/env bash
# Host-side smoke check of the three WordPress test sites.
set -uo pipefail
fail=0
for ver in 8.2 8.3 8.5; do
  base="https://wp${ver/./}.localhost:8444"
  front=$(curl -sk -w '\n%{http_code}' "$base/")
  fc=${front##*$'\n'}
  php=$(printf '%s' "$front" | grep -o 'Running PHP [0-9.]*' | head -1)
  page=$(curl -sk -o /dev/null -w '%{http_code}' "$base/sample-page/")
  login=$(curl -sk -w '\n%{http_code}' "$base/wp-login.php"); lc=${login##*$'\n'}
  printf '%s  front=%s "%s" sample-page=%s wp-login=%s wp-admin=%s\n' "$base" "$fc" "$php" "$page" "$lc" \
    "$(curl -sk -o /dev/null -w '%{http_code}->%{redirect_url}' "$base/wp-admin/")"
  [[ "$fc $page $lc" = "200 200 200" && "$php" == "Running PHP $ver."* && "$login" == *loginform* ]] || fail=1
done
[ $fail = 0 ] && echo "verify: OK" || echo "verify: FAILED"
exit $fail
