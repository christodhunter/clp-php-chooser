#!/usr/bin/env bash
# clp-php-probe.sh — READ-ONLY inspection of how CloudPanel wires PHP.
# Changes nothing: no installs, no restarts, no writes outside the report file.
# Run as root on a TEST CloudPanel server:  sudo bash clp-php-probe.sh
# Output: ./clp-php-probe-<host>-<date>.txt
set -u

OUT="clp-php-probe-$(hostname -s)-$(date +%Y%m%d-%H%M).txt"
APP=/home/clp/htdocs/app
DB="$APP/data/db.sq3"

exec > >(tee "$OUT") 2>&1

h() { printf '\n===== %s =====\n' "$*"; }
run() { printf '$ %s\n' "$*"; bash -c "$*" 2>&1 | head -n "${LIMIT:-60}"; }

[ "$(id -u)" -eq 0 ] || echo "WARNING: not root; some sections will be incomplete."

h "System"
run 'cat /etc/os-release | grep -E "^(PRETTY_NAME|VERSION_CODENAME)="'
run 'uname -m'
run 'dpkg-query -W -f="\${Package} \${Version}\n" cloudpanel'

h "CloudPanel package: dependencies (does it hard-depend on its own PHP builds?)"
run 'dpkg-query -W -f="Depends: \${Depends}\nPre-Depends: \${Pre-Depends}\nConflicts: \${Conflicts}\n" cloudpanel'
run 'ls /var/lib/dpkg/info/ | grep -E "^cloudpanel\." '
LIMIT=40 run 'grep -n -i "php" /var/lib/dpkg/info/cloudpanel.postinst /var/lib/dpkg/info/cloudpanel.preinst 2>/dev/null'

h "APT sources and pins"
run 'grep -rhs -E "^\s*(deb|URIs|Suites|Components)" /etc/apt/sources.list /etc/apt/sources.list.d/'
run 'for f in /etc/apt/preferences /etc/apt/preferences.d/*; do [ -f "$f" ] && { echo "--- $f"; cat "$f"; }; done'

h "Installed PHP packages and where each comes from"
LIMIT=200 run 'dpkg-query -W -f="\${Package}\t\${Version}\n" "php*" 2>/dev/null | awk "\$2!=\"\""'
for fpm in $(dpkg-query -W -f='${Package}\n' 'php*-fpm' 2>/dev/null | grep -E '^php[0-9.]+-fpm$'); do
  LIMIT=12 run "apt-cache policy $fpm"
done
LIMIT=12 run 'apt-cache policy php-common'

h "PHP trees on disk"
run 'ls -1 /etc/php/'
for d in /etc/php/*/; do
  v=$(basename "$d")
  echo "--- $v"
  ls -1 "$d" 2>/dev/null
  echo "pool.d: $(ls -1 "$d/fpm/pool.d" 2>/dev/null | wc -l) files"
  ls -1 "$d/fpm/pool.d" 2>/dev/null | head -5
  echo "conf.d (fpm): $(ls -1 "$d/fpm/conf.d" 2>/dev/null | tr '\n' ' ')"
done

h "One sample site pool (directive names and values, first pool found)"
POOL=$(ls /etc/php/*/fpm/pool.d/*.conf 2>/dev/null | grep -v -E '/(www|default|global)\.conf$' | head -1)
if [ -n "$POOL" ]; then
  echo "file: $POOL"
  grep -v -E '^\s*(;|$)' "$POOL" | head -60
  echo "dpkg owner: $(dpkg -S "$POOL" 2>/dev/null || echo 'not owned by any package (generated)')"
else
  echo "no site pool found"
fi

h "php.ini differences from package defaults (FPM, newest version)"
NEW=$(ls -1 /etc/php/ 2>/dev/null | sort -V | tail -1)
if [ -n "$NEW" ]; then
  run "dpkg -S /etc/php/$NEW/fpm/php.ini"
  run "ls -la /usr/lib/php/$NEW/ 2>/dev/null"
  if [ -f "/usr/lib/php/$NEW/php.ini-production" ]; then
    LIMIT=80 run "diff <(grep -v -E '^\s*(;|$)' /usr/lib/php/$NEW/php.ini-production) <(grep -v -E '^\s*(;|$)' /etc/php/$NEW/fpm/php.ini)"
  fi
fi

h "systemd units"
run 'systemctl list-units --all --no-pager --plain "php*-fpm.service" "clp*.service"'
run 'systemctl cat clp-php-fpm.service --no-pager'
NEWFPM=$(systemctl list-unit-files --no-pager --plain 'php*-fpm.service' | awk '{print $1}' | grep -E '^php[0-9.]+-fpm' | sort -V | tail -1)
[ -n "$NEWFPM" ] && run "systemctl cat $NEWFPM --no-pager"

h "Listening FPM ports (panel + sites)"
run 'ss -ltnp | grep -E "php-fpm|nginx" '

h "Nginx vhost -> PHP wiring (sample)"
run 'ls -1 /etc/nginx/sites-enabled/ | head'
run 'grep -rh "fastcgi_pass" /etc/nginx/sites-enabled/ | sort | uniq -c | head'

h "CloudPanel app source: plain PHP or encoded?"
if [ -d "$APP" ]; then
  run "ls -la $APP"
  TOTAL=$(find "$APP" -name '*.php' -not -path '*/vendor/*' 2>/dev/null | wc -l)
  ENC=$(grep -rlE 'ionCube|sg_load|<\?php //00|SourceGuardian|zend_loader' --include='*.php' "$APP" 2>/dev/null | grep -v '/vendor/' | wc -l)
  echo "non-vendor .php files: $TOTAL ; files with encoder markers: $ENC"
  LIMIT=10 run "grep -rlE 'ionCube|sg_load|<\?php //00|SourceGuardian' --include='*.php' $APP 2>/dev/null | grep -v /vendor/"
  echo "--- files that mention several PHP versions together (where the UI list may live):"
  LIMIT=30 run "grep -rlE \"['\\\"]8\.1['\\\"].{0,40}['\\\"]8\.2['\\\"]\" --include='*.php' --include='*.twig' --include='*.yaml' --include='*.js' $APP 2>/dev/null | grep -v /vendor/"
  LIMIT=30 run "grep -rnE \"['\\\"]8\.1['\\\"].{0,40}['\\\"]8\.2['\\\"]\" --include='*.php' --include='*.yaml' $APP 2>/dev/null | grep -v /vendor/ | cut -c1-220"
else
  echo "$APP not found"
fi

h "CloudPanel SQLite database (opened read-only)"
if [ -f "$DB" ]; then
  if command -v sqlite3 >/dev/null; then
    run "sqlite3 -readonly '$DB' '.tables'"
    LIMIT=80 run "sqlite3 -readonly '$DB' \"SELECT name, sql FROM sqlite_master WHERE type='table' AND lower(sql) LIKE '%php%';\""
    for t in $(sqlite3 -readonly "$DB" "SELECT name FROM sqlite_master WHERE type='table' AND lower(sql) LIKE '%php%';" 2>/dev/null); do
      echo "--- $t: php-related columns, distinct values"
      for c in $(sqlite3 -readonly "$DB" "SELECT name FROM pragma_table_info('$t') WHERE lower(name) LIKE '%php%' OR lower(name) LIKE '%version%' OR lower(name) LIKE '%port%';" 2>/dev/null); do
        run "sqlite3 -readonly '$DB' \"SELECT '$c', $c, count(*) FROM $t GROUP BY $c LIMIT 20;\""
      done
    done
  else
    echo "sqlite3 not installed (not installing it: this probe is read-only). Table list skipped."
  fi
else
  echo "$DB not found"
fi

h "clpctl commands"
run 'clpctl list --raw 2>/dev/null || clpctl list 2>/dev/null'

h "Cron / timers CloudPanel uses (could regenerate configs)"
run 'ls -la /etc/cron.d/ | grep -i -E "clp|cloudpanel"'
run 'cat /etc/cron.d/*clp* /etc/cron.d/*cloudpanel* 2>/dev/null'

echo
echo "Done. Report written to $OUT"
echo "Review it before sharing: it contains site domain names and usernames."
