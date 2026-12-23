# php.sh - discovery of PHP versions, packages, pools, ports, modules, ini handling.
# shellcheck shell=bash

php_versions() {
  local d
  for d in "$PHP_ETC"/*/; do
    [ -d "$d" ] || continue
    d=${d%/}; d=${d##*/}
    valid_version "$d" && printf '%s\n' "$d"
  done | sort -V
}

# installed_pkgs VER -> "name<TAB>version" for every installed php<ver>* package
installed_pkgs() {
  dpkg-query -W -f '${db:Status-Abbrev}\t${Package}\t${Version}\n' "php$1*" 2>/dev/null \
    | awk -F'\t' '$1 ~ /^ii/ { print $2 "\t" $3 }' | sort
}

# modules VER -> normalized loaded module names, one per line (CLI view)
php_modules() {
  local bin="/usr/bin/php$1"
  [ -x "$bin" ] || return 0
  "$bin" -m 2>/dev/null | while IFS= read -r line; do
    line=${line%$'\r'}
    case $line in ''|'['*) continue ;; esac
    normalize_module "$line"; printf '\n'
  done | sort -u
}

# pools VER -> "domain<TAB>listen<TAB>file"
pools() {
  local f info
  for f in "$PHP_ETC/$1/fpm/pool.d/"*.conf; do
    [ -f "$f" ] || continue
    info=$(pool_info "$f")
    [ -n "$info" ] && printf '%s\t%s\n' "$info" "$f"
  done
}

# port_open PORT : TCP connect check (bash /dev/tcp)
port_open() {
  timeout 3 bash -c ": </dev/tcp/127.0.0.1/$1" 2>/dev/null
}

# listen_ok LISTEN : port answers or unix socket exists
listen_ok() {
  local p
  p=$(listen_port "$1")
  if [ -n "$p" ]; then port_open "$p"; else [ -S "$1" ]; fi
}

fpm_active() { systemctl is-active --quiet "php$1-fpm"; }
fpm_test() { "/usr/sbin/php-fpm$1" -t >/dev/null 2>&1; }

fpm_pkg_version() { dpkg-query -W -f '${Version}' "php$1-fpm" 2>/dev/null || true; }

sapi_inis() { # VER -> sapi<TAB>path
  local f s
  for f in "$PHP_ETC/$1"/*/php.ini; do
    [ -f "$f" ] || continue
    s=${f%/php.ini}; s=${s##*/}
    printf '%s\t%s\n' "$s" "$f"
  done
}

# undedupe_ini VER : revert our own commenting so the next dedupe decides again for the new package set
undedupe_ini() {
  local sapi path
  while IFS=$'\t' read -r sapi path; do
    sed -i 's/^; clp-phpctl (loaded from conf.d): //' "$path"
  done < <(sapi_inis "$1")
}

# dedupe_ini VER : comment extension= lines already loaded from conf.d; keep .clporig backup.
dedupe_ini() {
  local ver=$1 sapi path confd line name changed
  while IFS=$'\t' read -r sapi path; do
    confd="$PHP_ETC/$ver/$sapi/conf.d"
    changed=0
    while IFS= read -r line; do
      name=$(printf '%s' "$line" | sed -n 's/^[[:space:]]*extension[[:space:]]*=[[:space:]]*"\{0,1\}\([A-Za-z0-9_.]*\)"\{0,1\}.*$/\1/p')
      [ -n "$name" ] || continue
      name=${name%.so}
      if grep -Eqs "^[[:space:]]*extension[[:space:]]*=[[:space:]]*\"?${name}(\.so)?\"?[[:space:]]*(;.*)?$" "$confd"/*.ini 2>/dev/null; then
        [ -e "$path.clporig" ] || cp -p "$path" "$path.clporig"
        sed -i "s|^\([[:space:]]*extension[[:space:]]*=[[:space:]]*\"\{0,1\}${name}\(\.so\)\{0,1\}\"\{0,1\}.*\)\$|; clp-phpctl (loaded from conf.d): \1|" "$path"
        changed=1
        say "    $sapi php.ini: commented duplicate extension=$name"
      fi
    done < <(grep -E '^[[:space:]]*extension[[:space:]]*=' "$path" 2>/dev/null || true)
    : "$changed"
  done < <(sapi_inis "$ver")
}

# ini_warnings VER : prints load warnings from CLI and fpm config test
ini_warnings() {
  local ver=$1 out=""
  [ -x "/usr/bin/php$ver" ] && out+=$("/usr/bin/php$ver" -m 2>&1 >/dev/null || true)
  out+=$'\n'$("/usr/sbin/php-fpm$ver" -t 2>&1 || true)
  printf '%s\n' "$out" | grep -Ei "unable to load|already loaded|module .* is already|cannot load" || true
}

# ini_value VER SAPI KEY
ini_value() {
  sed -n "s/^[[:space:]]*$3[[:space:]]*=[[:space:]]*//p" "$PHP_ETC/$1/$2/php.ini" | tail -n1 | tr -d '\r'
}

panel_healthy() { # prints reason on failure
  local s code
  for s in clp-nginx clp-php-fpm; do
    systemctl is-active --quiet "$s" || { echo "$s is not active"; return 1; }
  done
  local try
  for try in 1 2 3; do   # a cold or busy panel can miss one 10 s window; retry only when nothing answered at all
    code=$(curl -sk -o /dev/null -m 10 -w '%{http_code}' "$PANEL_URL" || true)
    case $code in 200|301|302|303) return 0 ;; 000|"") [ "$try" -lt 3 ] && sleep 3 ;; *) break ;; esac
  done
  echo "panel answered HTTP ${code:-none} (expected 302)"
  return 1
}

# upgrade_sim : cached `apt-get -s upgrade` output path
UPGRADE_SIM=""
upgrade_sim_file() {
  if [ -z "$UPGRADE_SIM" ] || [ ! -f "$UPGRADE_SIM" ]; then
    UPGRADE_SIM=$(mktemp /tmp/clp-phpctl-upg.XXXXXX)
    apt-get -s -o Debug::NoLocking=1 upgrade >"$UPGRADE_SIM" 2>&1 || true
  fi
  printf '%s' "$UPGRADE_SIM"
}
