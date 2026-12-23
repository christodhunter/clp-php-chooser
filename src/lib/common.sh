# common.sh - constants, logging, output, JSON helpers, locking. Sourced by clp-phpctl.
# shellcheck shell=bash

# The VERSION file is the single source: next to the libs when installed, at the repository root in a source tree.
CLP_PHPCTL_VERSION=unknown
for _v in "$(dirname "${BASH_SOURCE[0]}")/VERSION" "$(dirname "${BASH_SOURCE[0]}")/../../VERSION"; do
  if [ -r "$_v" ]; then read -r CLP_PHPCTL_VERSION <"$_v" || true; break; fi
done
unset _v

# ---- test mode (L8) -------------------------------------------------------------------------------------------------
# Test hooks and path overrides (CLP_PHPCTL_TEST_*, CLP_PHPCTL_{STATE,LOG,LOCK,CONF,HELPER_CONF,SURY_FPR_FILE}, helper.conf
# test_pause_after, CLP_PATCHER_TEST_*) are inert in production: they only count while the root-owned marker file
# /etc/clp-phpctl/test-mode exists (regular file, not a symlink, owner root, not group/other-writable; when it holds a pid
# that process must still be alive, so a marker left by a finished test run switches itself off). The test runner creates
# and removes it. An attacker-influenced environment (sudo env_keep, cron) cannot turn a hook on.
TESTMODE_FILE=/etc/clp-phpctl/test-mode
test_mode() {
  local f=$TESTMODE_FILE own mode pid
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  { read -r own mode; } < <(stat -c '%u %a' "$f" 2>/dev/null) || return 1
  [ "$own" = 0 ] || return 1
  [[ $mode =~ ^[0-7]+$ ]] && (( (8#$mode & 8#022) == 0 )) || return 1
  pid=$(head -c 16 "$f" 2>/dev/null | tr -dc '0-9')
  [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null
}
# test_env NAME DEFAULT -> value of $NAME when test mode is on and it is set, else DEFAULT
test_env() { local v=${!1:-}; if [ -n "$v" ] && test_mode; then printf '%s' "$v"; else printf '%s' "$2"; fi; }
# test_flag NAME [VALUE=1] -> 0 when test mode is on and $NAME equals VALUE
test_flag() { [ "${!1:-}" = "${2:-1}" ] && test_mode; }

STATE_DIR="$(test_env CLP_PHPCTL_STATE /var/lib/clp-phpctl)"
LOG_FILE="$(test_env CLP_PHPCTL_LOG /var/log/clp-phpctl.log)"
LOCK_DIR="/run/clp-phpctl-locks"    # root-only (0700); every flock target lives here
LOCK_FILE="$(test_env CLP_PHPCTL_LOCK "$LOCK_DIR/clp-phpctl.lock")"
PREF_DIR="/etc/apt/preferences.d"
CP_PREF="$PREF_DIR/00packages.cloudpanel.io.pref"
PHP_ETC="/etc/php"
SURY_LIST="/etc/apt/sources.list.d/php-sury.list"
SURY_KEY_LIVE="/etc/apt/keyrings/clp-phpctl-sury.gpg"      # verified key, used with signed-by=
SURY_LEGACY_KEYRING="/usr/share/keyrings/debsuryorg-archive-keyring.gpg"   # old versions of this tool installed this package
# apt network hardening (every apt call that can touch the network)
APT_NET=(-o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Acquire::Retries=2 -o DPkg::Lock::Timeout=120)
PANEL_URL="https://127.0.0.1:8443/"
# Panel-critical PHP versions (L11): the fixed list 8.1 8.4 plus every version the panel's own php-fpm unit
# (clp-php-fpm.service) runs, so a CloudPanel that moves its panel to another PHP stays protected.
# Only ever adds to the fixed list, never removes from it. Why the fixed pair (see critical_reason):
#   8.1  /usr/bin/clpctlWrapper and the cloudpanel postinst (install and update) call /usr/bin/php8.1
#   8.4  the postinst makes it the default `php` (update-alternatives) and runs Composer with it
PANEL_CRITICAL_FIXED="8.1 8.4"
panel_unit_versions() {
  local d dirs v out=""
  dirs=$(test_env CLP_PHPCTL_UNIT_DIRS "/etc/systemd/system /usr/lib/systemd/system /lib/systemd/system")
  for d in $dirs; do
    [ -f "$d/clp-php-fpm.service" ] || continue
    for v in $(grep -E '^Exec(Start|Reload)=' "$d/clp-php-fpm.service" 2>/dev/null | grep -Eo 'php-?fpm[0-9]+\.[0-9]+' | grep -Eo '[0-9]+\.[0-9]+'); do
      case " $out " in *" $v "*) ;; *) out+="${out:+ }$v" ;; esac
    done
  done
  printf '%s' "$out"
}
PANEL_UNIT_VERSIONS="$(panel_unit_versions)"
panel_critical_list() {
  local v out="$PANEL_CRITICAL_FIXED"
  for v in $PANEL_UNIT_VERSIONS; do
    case " $out " in *" $v "*) ;; *) out+=" $v" ;; esac
  done
  printf '%s' "$out"
}
PANEL_CRITICAL="$(panel_critical_list)"
# why a version is panel-critical (empty for any other); shown by status, the web page and the switch refusal
critical_reason() {
  local r=""
  case " $PANEL_UNIT_VERSIONS " in *" $1 "*) r="The panel itself runs on it (clp-php-fpm.service)" ;; esac
  case $1 in
    8.1) r+="${r:+; }CloudPanel's clpctl command and updates use it" ;;
    8.4) r+="${r:+; }CloudPanel makes it the default command-line PHP (php, Composer, WP-CLI)" ;;
  esac
  printf '%s' "$r"
}

# Exit codes (see README)
EX_OK=0
EX_FAIL=1       # aborted by a check or failed (state rolled back / untouched)
EX_REFUSED=2    # refused (panel-critical version, doctor FAIL, nothing to roll back)
EX_USAGE=3
EX_NOTROOT=4
EX_LOCKED=5
EX_ROLLBACK_FAILED=6

JSON=0
STEPS=()
WARNINGS=()

log() { # log LEVEL message...
  local lvl=$1; shift
  printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$lvl" "$*" >>"$LOG_FILE" 2>/dev/null || true
}

# ---- audit: one "AUDIT" line per mutating action in the log (who, what, version, job, outcome; no secrets) ----
# actor = the panel admin when the root helper started us (CLP_PHPCTL_ACTOR, set from the web service's validated
# X-Phpctl-User), else the unix user (the sudo user when run through sudo). via= is always the unix account.
AUDIT_ACTION=""; AUDIT_VER=""; AUDIT_TARGET=""; AUDIT_DRY=0
audit_clean() { printf '%s' "${1:-}" | LC_ALL=C tr -cd 'A-Za-z0-9._@+:-' | cut -c1-80; }
audit_actor() {
  local via a=${CLP_PHPCTL_ACTOR:-}
  via="unix:$(audit_clean "${SUDO_USER:-$(id -un 2>/dev/null || echo "uid$(id -u)")}")"
  if [[ $a =~ ^(panel|unix):[A-Za-z0-9._@+-]{1,64}$ ]]; then printf 'actor=%s via=%s' "$a" "$via"; else printf 'actor=%s via=%s' "$via" "$via"; fi
}
audit_begin() { # ACTION VER TARGET DRY
  AUDIT_ACTION=$1; AUDIT_VER=${2:-}; AUDIT_TARGET=${3:-}; AUDIT_DRY=${4:-0}
  log INFO "start $AUDIT_ACTION ver=${AUDIT_VER:--} target=${AUDIT_TARGET:--} dry_run=$AUDIT_DRY $(audit_actor)"
}
audit_end() { # EXITCODE
  [ -n "$AUDIT_ACTION" ] || return 0
  local res=ok code=$1
  [ "$code" = 0 ] || res=failed
  [ "$code" != 6 ] || res=rollback_failed
  log AUDIT "$(audit_actor) action=$AUDIT_ACTION ver=${AUDIT_VER:--} target=${AUDIT_TARGET:--} dry_run=$AUDIT_DRY job=$(audit_clean "${CLP_PHPCTL_JOB:--}") result=$res exit=$code"
  AUDIT_ACTION=""
}

say() { # human progress line (suppressed in --json mode, always logged)
  log INFO "$*"
  if [ "$JSON" -eq 0 ]; then printf '%s\n' "$*"; fi
}

step() { STEPS+=("$*"); say "==> $*"; }
warn() { WARNINGS+=("$*"); log WARN "$*"; if [ "$JSON" -eq 0 ]; then printf 'warning: %s\n' "$*" >&2; fi; }

json_esc() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  # drop remaining control characters
  s=$(printf '%s' "$s" | LC_ALL=C tr -d '\000-\010\013\014\016-\037')
  printf '%s' "$s"
}
jstr() { printf '"%s"' "$(json_esc "$1")"; }
jbool() { if [ "$1" = 1 ] || [ "$1" = true ]; then printf 'true'; else printf 'false'; fi; }
jnum() { case $1 in ''|*[!0-9-]*) printf 'null' ;; *) printf '%s' "$1" ;; esac; }
jarr_str() { # jarr_str items... -> ["a","b"]
  local first=1 i
  printf '['
  for i in "$@"; do
    if [ $first -eq 0 ]; then printf ','; fi
    first=0
    jstr "$i"
  done
  printf ']'
}

# jget FILE KEY : read a string/number/bool value from our flat one-key-per-line JSON state files
jget() {
  [ -f "$1" ] || return 0
  sed -n 's/^ *"'"$2"'": *"\{0,1\}\([^"]*\)"\{0,1\},\{0,1\}$/\1/p' "$1" | head -n1
}

die() { # die CODE message
  local code=$1; shift
  log ERROR "$*"
  audit_end "$code"
  if [ "$JSON" -eq 1 ]; then
    printf '{"ok":false,"exit_code":%s,"error":%s}\n' "$code" "$(jstr "$*")"
  else
    printf 'error: %s\n' "$*" >&2
  fi
  exit "$code"
}

# emit_result CMD OK(0/1) EXITCODE MESSAGE [extra-json-fragment ,"k":v...]
emit_result() {
  local cmd=$1 ok=$2 code=$3 msg=$4 extra=${5:-}
  audit_end "$code"
  if [ "$JSON" -eq 1 ]; then
    printf '{"command":%s,"ok":%s,"exit_code":%s,"message":%s,"steps":%s,"warnings":%s%s}\n' \
      "$(jstr "$cmd")" "$(jbool "$ok")" "$code" "$(jstr "$msg")" \
      "$(jarr_str "${STEPS[@]+"${STEPS[@]}"}")" "$(jarr_str "${WARNINGS[@]+"${WARNINGS[@]}"}")" "$extra"
  else
    if [ "$ok" = 1 ]; then printf '%s\n' "$msg"; else printf 'FAILED: %s\n' "$msg" >&2; fi
  fi
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then die "$EX_NOTROOT" "clp-phpctl must be run as root"; fi
}

# secure_lockfile FILE : root-owned 0600 file; the default lock directory is root-only 0700
secure_lockfile() {
  local f=$1 d
  d=$(dirname "$f")
  if [ "$d" = "$LOCK_DIR" ]; then
    ( umask 077; mkdir -p "$d" ) 2>/dev/null || true
    chown root:root "$d" 2>/dev/null || true; chmod 700 "$d" 2>/dev/null || true
    # world-readable lock files of older versions (any local user could hold flock on them)
    rm -f /run/clp-phpctl.lock /run/clp-phpctl-patcher.lock /run/clp-phpctl-spawn.lock 2>/dev/null || true
  else
    mkdir -p "$d" 2>/dev/null || true
  fi
  ( umask 077; : >>"$f" ) 2>/dev/null || true
  chown root:root "$f" 2>/dev/null || true; chmod 600 "$f" 2>/dev/null || true
}

take_lock() {
  secure_lockfile "$LOCK_FILE"
  exec 9>>"$LOCK_FILE"
  if ! flock -n 9; then die "$EX_LOCKED" "another clp-phpctl mutating command is running (lock $LOCK_FILE)"; fi
}

valid_version() { [[ ${1:-} =~ ^[0-9]+\.[0-9]+$ ]]; }
is_critical() { local v; for v in $PANEL_CRITICAL; do [ "$v" = "$1" ] && return 0; done; return 1; }
ts_now() { date '+%Y%m%d-%H%M%S'; }
