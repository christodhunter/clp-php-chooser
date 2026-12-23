# detect.sh - pure helper functions (no side effects); unit-tested with fixtures.
# shellcheck shell=bash

DISTRO_HOST_RE='^(([a-z0-9-]+\.)*(archive|security|ports)\.ubuntu\.com|([a-z0-9-]+\.)*debian\.org|deb\.debian\.org)$'
SURY_HOST="packages.sury.org"

# Host CloudPanel's repo is served from (taken from its pin file, fallback to its list file).
cp_host() {
  local h=""
  if [ -f "$CP_PREF" ]; then h=$(sed -n 's/^Pin: *origin *//p' "$CP_PREF" | head -n1 | tr -d ' \r'); fi
  if [ -z "$h" ] && [ -f /etc/apt/sources.list.d/packages.cloudpanel.io.list ]; then
    h=$(sed -n 's#^deb *\(\[[^]]*\] *\)\{0,1\}https\{0,1\}://\([^/ ]*\).*#\2#p' /etc/apt/sources.list.d/packages.cloudpanel.io.list | head -n1)
  fi
  printf '%s' "$h"
}

# host_matches_source HOST SOURCE
host_matches_source() {
  local host=$1 src=$2
  case $src in
    sury) [ "$host" = "$SURY_HOST" ] ;;
    cloudpanel) local c; c=$(cp_host); [ -n "$c" ] && [ "$host" = "$c" ] ;;
    distro) [[ $host =~ $DISTRO_HOST_RE ]] ;;
    *) return 1 ;;
  esac
}

# any_host_matches "h1,h2" SOURCE
any_host_matches() {
  local hosts=$1 src=$2 h
  local IFS=,
  for h in $hosts; do
    [ -n "$h" ] && host_matches_source "$h" "$src" && return 0
  done
  return 1
}

# detect_source VERSION "host1,host2"  -> cloudpanel|sury|distro|unknown
detect_source() {
  local ver=$1 hosts=${2:-}
  case $ver in
    *+clp*) echo cloudpanel; return ;;
    *debsuryorg*|*sury*) echo sury; return ;;
  esac
  if any_host_matches "$hosts" cloudpanel; then echo cloudpanel; return; fi
  if any_host_matches "$hosts" sury; then echo sury; return; fi
  if any_host_matches "$hosts" distro; then echo distro; return; fi
  case $ver in
    *ubuntu*|*+deb[0-9]*|*~deb[0-9]*|*deb[0-9]*u[0-9]*) echo distro; return ;;
  esac
  echo unknown
}

# normalize_module "Zend OPcache" -> opcache
normalize_module() {
  local m
  m=${1,,}; m=${m// /}     # no subprocess: status calls this for every module of every version
  case $m in zendopcache) m=opcache ;; esac
  printf '%s' "$m"
}

# ext_builtin MODULE : modules compiled into every php binary (no package needed)
ext_builtin() {
  case $1 in
    core|date|filter|hash|json|libxml|openssl|pcre|random|reflection|session|spl|standard|zlib|sodium|pcntl) return 0 ;;
  esac
  return 1
}

# Modules that became part of the PHP core binary in a given version: they are listed by `php -m` but have no
# php<ver>-<name> package from that version on (so "no equivalent package" is not "missing").
# Evidence (verified against the real Sury php8.5 packages, see docs/builtin-ext.md): no php8.5-opcache/-lexbor/-uri
# package exists in Sury or CloudPanel; php8.5 -m from Sury 8.5.14 lists "Zend OPcache", lexbor and uri without any
# extension package. A wrongly listed module cannot hide a loss: verify_state fails and rolls back when a module that
# was loaded before is not loaded after the switch.
BUILTIN_SINCE="opcache:8.5 lexbor:8.5 uri:8.5"

ver_ge() { # A B : version A >= version B (X.Y)
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

# ext_builtin_in VER MODULE : compiled in for every php binary, or part of the core since a version <= VER
ext_builtin_in() {
  local ver=$1 mod=$2 e
  ext_builtin "$mod" && return 0
  for e in $BUILTIN_SINCE; do
    if [ "${e%%:*}" = "$mod" ] && ver_ge "$ver" "${e#*:}"; then return 0; fi
  done
  return 1
}

# ext_suffix MODULE -> package suffix (php<ver>-<suffix>)
ext_suffix() {
  case $1 in
    mysqli|mysqlnd|pdo_mysql) echo mysql ;;
    pdo_sqlite|sqlite3) echo sqlite3 ;;
    pdo_pgsql|pgsql) echo pgsql ;;
    pdo_odbc|odbc) echo odbc ;;
    pdo_dblib) echo sybase ;;
    dom|simplexml|xml|xmlreader|xmlwriter) echo xml ;;
    imagick) echo imagick ;;
    *) echo "$1" ;;
  esac
}

# Extensions CloudPanel ships inside its php<ver>-fpm/cli packages (no separate package).
CP_BUNDLED="imagick memcached redis mcrypt"

# pool_info FILE -> "domain<TAB>listen" ; empty when the file is not a site pool
pool_info() {
  local f=$1 base
  base=$(basename "$f")
  case $base in default.conf|global.conf|www.conf) return 0 ;; esac
  awk -F= '
    /^\[/ { gsub(/[\[\] \r]/, "", $0); if (dom == "") dom = $0; next }
    /^[ \t]*listen[ \t]*=/ { v=$2; for (i=3;i<=NF;i++) v=v "=" $i; gsub(/^[ \t]+|[ \t\r]+$/, "", v); if (lsn == "") lsn = v }
    END { if (dom != "") printf "%s\t%s\n", dom, lsn }
  ' "$f"
}

# listen_port LISTEN -> port number or empty (unix socket)
listen_port() {
  case $1 in
    *:[0-9]*) printf '%s' "${1##*:}" ;;
    [0-9]*) printf '%s' "$1" ;;
  esac
}

# policy_parse : reads `apt-cache policy` output on stdin, prints
# pkg<TAB>installed<TAB>candidate<TAB>candidate_hosts(csv)<TAB>installed_hosts(csv)
policy_parse() {
  awk '
    function host(u,   h) { h = u; sub(/^[a-z]+:\/\//, "", h); sub(/\/.*/, "", h); return h }
    function addhost(ver, h,   k) { k = ver SUBSEP h; if (!(k in seen)) { seen[k] = 1; hs[ver] = (hs[ver] == "" ? h : hs[ver] "," h) } }
    function flush() {
      if (pkg != "") {
        printf "%s\t%s\t%s\t%s\t%s\n", pkg, inst, cand, hs[cand], (inst in hs ? hs[inst] : "")
      }
      delete hs; delete seen; pkg = ""; inst = ""; cand = ""; cur = ""
    }
    /^[^ ]/ { flush(); pkg = $1; sub(/:$/, "", pkg); next }
    /^  Installed:/ { inst = $2; next }
    /^  Candidate:/ { cand = $2; next }
    $1 ~ /^[0-9]+$/ && ($2 ~ /^[a-z]+:\/\// || $2 ~ /^\//) { if (substr($2,1,1) != "/") addhost(cur, host($2)); next }
    /^ \*\*\* / { cur = $2; next }
    /^     [^ ]/ { cur = $1; next }
    END { flush() }
  '
}

# sim_actions : parse `apt-get -s` output on stdin to "Inst|Remv|Conf<TAB>pkg"
sim_actions() {
  awk '/^(Inst|Remv|Conf) / { print $1 "\t" $2 }'
}
