# prune.sh - retention for the saved pre-switch states in /var/lib/clp-phpctl/<ver>/<timestamp>/ and disk usage.
# shellcheck shell=bash
#
# Each real switch saves the exact .debs and php.ini copies (tens of MB). `clp-phpctl prune` keeps the newest N states
# per version and never deletes a state that is still needed:
#   - the one a pending journal (pending.json) refers to (state_dir),
#   - the one current.json refers to (doctor compares php.ini md5s and the extension list against it),
#   - the latest rollback target (what `clp-phpctl rollback <ver>` picks: newest complete state without rolled_back),
#   - the newest complete state saved while php<ver> came from CloudPanel (extension baseline for plans).
# Configuration (root-owned, key=value): /etc/clp-phpctl/clp-phpctl.conf, fallback /etc/clp-phpctl/helper.conf
#   keep_states=5          newest N states per version (1..100)
#   state_warn_mb=500      doctor WARNs when /var/lib/clp-phpctl is larger than this

CONF_MAIN="$(test_env CLP_PHPCTL_CONF /etc/clp-phpctl/clp-phpctl.conf)"
CONF_HELPER="$(test_env CLP_PHPCTL_HELPER_CONF /etc/clp-phpctl/helper.conf)"
KEEP_DEFAULT=5
WARN_MB_DEFAULT=500
STATE_TS_RE='^[0-9]{8}-[0-9]{6}$'

prune_help() {
  cat <<'H'
Usage: clp-phpctl prune [--keep N] [--dry-run] [--json]

Deletes old saved pre-switch states under /var/lib/clp-phpctl/<ver>/<timestamp>/ (the .debs and php.ini
copies), keeping the newest N per version (default 5; keep_states=N in /etc/clp-phpctl/clp-phpctl.conf or
helper.conf; --keep overrides). Never deleted, even beyond N:
  - the state a pending journal (interrupted switch) refers to,
  - the state of current.json (the last switch/rollback),
  - the latest rollback target (what `clp-phpctl rollback <ver>` would use),
  - the newest complete state saved while the version came from CloudPanel (extension baseline).
Incomplete states that nothing refers to are removed. --dry-run lists what would go and changes nothing.
Runs automatically after every successful switch/rollback (for that version).
Exit codes: 0 ok, 3 usage, 4 not root, 5 locked.
H
}

conf_value() { # KEY -> value from clp-phpctl.conf, else helper.conf (first match wins)
  local f v
  for f in "$CONF_MAIN" "$CONF_HELPER"; do
    [ -r "$f" ] || continue
    v=$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\([0-9][0-9]*\)[[:space:]]*\$/\1/p" "$f" | tail -n1)
    if [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
  done
  return 1
}
conf_keep() { local v; v=$(conf_value keep_states) || v=$KEEP_DEFAULT; [ "$v" -ge 1 ] 2>/dev/null || v=1; [ "$v" -le 100 ] || v=100; printf '%s' "$v"; }
conf_warn_mb() { local v; v=$(conf_value state_warn_mb) || v=$WARN_MB_DEFAULT; [ "$v" -ge 1 ] 2>/dev/null || v=$WARN_MB_DEFAULT; printf '%s' "$v"; }

MIN_FREE_MB_DEFAULT=300
conf_min_free_mb() { local v; v=$(conf_value min_free_mb) || v=$MIN_FREE_MB_DEFAULT; [ "$v" -ge 1 ] 2>/dev/null || v=$MIN_FREE_MB_DEFAULT; printf '%s' "$v"; }
# free_space_check -> 0 when the file system holding $STATE_DIR has at least min_free_mb free (default 300); else prints why
free_space_check() {
  local free need
  need=$(conf_min_free_mb)
  free=$(df -Pm "$STATE_DIR" 2>/dev/null | awk 'NR==2{print $4}')
  case $free in ''|*[!0-9]*) return 0 ;; esac    # cannot tell: do not block
  if [ "$free" -lt "$need" ]; then
    echo "not enough free disk space for the pre-switch state: $free MB free on the file system of $STATE_DIR, at least $need MB required (min_free_mb in /etc/clp-phpctl/clp-phpctl.conf). Free some space (clp-phpctl prune --keep 1 removes old saved states) and retry. Nothing was changed."
    return 1
  fi
}

# state_list VER -> timestamps, newest first
state_list() {
  local d=$STATE_DIR/$1 t
  [ -d "$d" ] || return 0
  for t in $(ls -1 "$d" 2>/dev/null | grep -E "$STATE_TS_RE" | sort -r); do
    [ -d "$d/$t" ] && [ ! -L "$d/$t" ] && printf '%s\n' "$t"
  done
}

# rollback_target VER -> timestamp that `clp-phpctl rollback VER` (without --to) would use, or nothing
rollback_target() {
  local t
  for t in $(state_list "$1"); do
    if [ -f "$STATE_DIR/$1/$t/complete" ] && [ ! -f "$STATE_DIR/$1/$t/rolled_back" ]; then printf '%s' "$t"; return 0; fi
  done
  return 0
}

# protected_states VER -> "timestamp<TAB>reason" lines
protected_states() {
  local ver=$1 base=$STATE_DIR/$1 sd t
  if [ -f "$base/pending.json" ]; then
    sd=$(jget "$base/pending.json" state_dir); t=${sd##*/}
    [[ $t =~ $STATE_TS_RE ]] && printf '%s\tpending journal\n' "$t"
  fi
  if [ -f "$base/current.json" ]; then
    sd=$(jget "$base/current.json" state_dir); t=${sd##*/}
    [[ $t =~ $STATE_TS_RE ]] && printf '%s\tcurrent state\n' "$t"
    sd=$(jget "$base/current.json" ext_file); sd=${sd%/*}; t=${sd##*/}
    [[ $t =~ $STATE_TS_RE ]] && printf '%s\tcurrent extension list\n' "$t"
  fi
  t=$(rollback_target "$ver"); [ -z "$t" ] || printf '%s\trollback target\n' "$t"
  for t in $(state_list "$ver"); do
    if [ -f "$base/$t/complete" ] && [ "$(cat "$base/$t/source" 2>/dev/null)" = cloudpanel ]; then printf '%s\tCloudPanel baseline\n' "$t"; break; fi
  done
}

kb_of() { { du -sk "$1" 2>/dev/null || true; } | cut -f1; }

# PRUNE_* results (one entry per line): "ver<TAB>ts<TAB>kb<TAB>reason"
PRUNE_DELETED=(); PRUNE_KEPT_PROTECTED=(); PRUNE_FREED_KB=0

# prune_version VER KEEP DRY(0/1)
prune_version() {
  local ver=$1 keep=$2 dry=$3 t i=0 why kb prot reasons base=$STATE_DIR/$1
  prot=$(protected_states "$ver")
  for t in $(state_list "$ver"); do
    i=$((i+1))
    reasons=$(printf '%s\n' "$prot" | awk -F'\t' -v t="$t" '$1==t {print $2}' | paste -sd, -)
    why=""
    if [ -n "$reasons" ]; then
      [ "$i" -le "$keep" ] || PRUNE_KEPT_PROTECTED+=("$ver"$'\t'"$t"$'\t'"$(kb_of "$base/$t")"$'\t'"$reasons")
      continue
    fi
    if [ ! -f "$base/$t/complete" ]; then why="incomplete state"
    elif [ "$i" -gt "$keep" ]; then why="older than the newest $keep"
    else continue
    fi
    kb=$(kb_of "$base/$t"); kb=${kb:-0}
    if [ "$dry" -eq 0 ]; then
      [ -d "$base/$t" ] && [ ! -L "$base/$t" ] && [[ $t =~ $STATE_TS_RE ]] || continue
      rm -rf --one-file-system -- "${base:?}/${t:?}" || { warn "could not delete $base/$t"; continue; }
      log INFO "prune: deleted $base/$t ($why, ${kb} KB)"
    fi
    PRUNE_DELETED+=("$ver"$'\t'"$t"$'\t'"$kb"$'\t'"$why")
    PRUNE_FREED_KB=$((PRUNE_FREED_KB + kb))
  done
}

# prune_versions KEEP DRY [VER...] : all versions that have saved states when no VER is given
prune_versions() {
  local keep=$1 dry=$2 d v; shift 2
  PRUNE_DELETED=(); PRUNE_KEPT_PROTECTED=(); PRUNE_FREED_KB=0
  if [ $# -gt 0 ]; then
    for v in "$@"; do prune_version "$v" "$keep" "$dry"; done
  else
    for d in "$STATE_DIR"/*/; do
      v=${d%/}; v=${v##*/}
      valid_version "$v" && prune_version "$v" "$keep" "$dry"
    done
  fi
  return 0
}

cmd_prune() {
  local keep="" keep_given=0 dry=0 a
  while [ $# -gt 0 ]; do
    a=$1; shift
    case $a in
      --json) JSON=1 ;;
      --dry-run) dry=1 ;;
      --keep) [ $# -gt 0 ] || die "$EX_USAGE" "prune: --keep needs a number from 1 to 100"; keep=$1; keep_given=1; shift ;;
      --keep=*) keep=${a#*=}; keep_given=1 ;;
      -h|--help) prune_help; return 0 ;;
      *) die "$EX_USAGE" "prune: unknown argument $a" ;;
    esac
  done
  if [ $keep_given -eq 1 ]; then
    [[ $keep =~ ^[0-9]{1,3}$ ]] && [ "$keep" -ge 1 ] && [ "$keep" -le 100 ] || die "$EX_USAGE" "prune: --keep needs a number from 1 to 100"
  else
    keep=$(conf_keep)
  fi
  require_root
  audit_begin prune "" "" "$dry"
  [ $dry -eq 1 ] || { take_lock; cli_traps; }
  prune_versions "$keep" "$dry"
  local r ver ts kb why dj="" pj="" mb
  for r in "${PRUNE_DELETED[@]+"${PRUNE_DELETED[@]}"}"; do
    IFS=$'\t' read -r ver ts kb why <<<"$r"
    dj+="${dj:+,}{\"version\":$(jstr "$ver"),\"state\":$(jstr "$ts"),\"kb\":$(jnum "$kb"),\"reason\":$(jstr "$why")}"
    [ "$JSON" -eq 1 ] || printf '%s php%s %s  %s KB  (%s)\n' "$([ $dry -eq 1 ] && echo 'would delete' || echo deleted)" "$ver" "$ts" "$kb" "$why"
  done
  for r in "${PRUNE_KEPT_PROTECTED[@]+"${PRUNE_KEPT_PROTECTED[@]}"}"; do
    IFS=$'\t' read -r ver ts kb why <<<"$r"
    pj+="${pj:+,}{\"version\":$(jstr "$ver"),\"state\":$(jstr "$ts"),\"kb\":$(jnum "$kb"),\"reason\":$(jstr "$why")}"
    [ "$JSON" -eq 1 ] || printf 'kept (protected, beyond the newest %s) php%s %s  (%s)\n' "$keep" "$ver" "$ts" "$why"
  done
  mb=$((PRUNE_FREED_KB / 1024))
  emit_result prune 1 0 "$([ $dry -eq 1 ] && echo 'dry run: would free' || echo freed) ${mb} MB in ${#PRUNE_DELETED[@]} saved state(s); keeping the newest $keep per version" \
    ",\"dry_run\":$(jbool $dry),\"keep\":$keep,\"freed_kb\":$PRUNE_FREED_KB,\"deleted\":[${dj}],\"kept_protected\":[${pj}]"
  return 0
}

# auto_prune VER : after a successful switch/rollback; never fails the caller
auto_prune() {
  local keep n
  keep=$(conf_keep)
  prune_versions "$keep" 0 "$1" || true
  n=${#PRUNE_DELETED[@]}
  [ "$n" -eq 0 ] || say "    pruned $n old saved state(s) of php$1 ($((PRUNE_FREED_KB / 1024)) MB), keeping the newest $keep"
  return 0
}

# ---- disk usage ----------------------------------------------------------------
# state_usage_kb [VER] : size of all saved states (or one version's directory)
state_usage_kb() { if [ -n "${1:-}" ]; then kb_of "$STATE_DIR/$1"; else kb_of "$STATE_DIR"; fi; }
state_count() { state_list "$1" | grep -c . || true; }
