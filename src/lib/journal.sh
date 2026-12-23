# journal.sh - transaction journal, traps and `clp-phpctl recover` (crash safety for switch/rollback).
# shellcheck shell=bash
#
# Before the first change of a mutating command we write $STATE_DIR/<ver>/pending.json (0600). It stays until the
# command succeeded or its rollback completed. A SIGKILL/OOM/reboot leaves it behind: `doctor` reports FAIL and
# `clp-phpctl recover` (also run first by switch, rollback and the root helper) finishes the rollback.
# Phases, in order: begun prestate sources pin install installed   (>= install: packages may have changed)

J_VER=""; J_KIND=""; J_TARGET=""; J_PREDIR=""; J_PHASE=""; J_PIN_EXISTED=0; J_LIST_EXISTED=0; J_LIST_TOUCHED=0
TXN_ACTIVE=0; TXN_BUSY=0; PLAN_TMP=""; TEST_SLEEP_PID=""

journal_file() { printf '%s/%s/pending.json' "$STATE_DIR" "$1"; }
journal_pinfile() { printf '%s/%s/pending.pin' "$STATE_DIR" "$1"; }
journal_listfile() { printf '%s/%s/pending.list' "$STATE_DIR" "$1"; }
journal_exists() { [ -f "$(journal_file "$1")" ]; }

journal_flush() {
  local f tmp
  f=$(journal_file "$J_VER"); tmp="$f.tmp"
  (
    umask 077
    {
      printf '{\n'
      printf '  "version": %s,\n' "$(jstr "$J_VER")"
      printf '  "kind": %s,\n' "$(jstr "$J_KIND")"
      printf '  "target": %s,\n' "$(jstr "$J_TARGET")"
      printf '  "state_dir": %s,\n' "$(jstr "$J_PREDIR")"
      printf '  "phase": %s,\n' "$(jstr "$J_PHASE")"
      printf '  "pin_existed": "%s",\n' "$J_PIN_EXISTED"
      printf '  "list_existed": "%s",\n' "$J_LIST_EXISTED"
      printf '  "list_touched": "%s",\n' "$J_LIST_TOUCHED"
      printf '  "started": %s\n' "$(jstr "$(date '+%Y-%m-%d %H:%M:%S')")"
      printf '}\n'
    } >"$tmp"
  ) && mv -f "$tmp" "$f"
}

test_pause() { # NAME : test hook, honoured only in test mode (marker file) and when CLP_PHPCTL_TEST_PAUSE_AFTER=NAME
  [ "${CLP_PHPCTL_TEST_PAUSE_AFTER:-}" = "$1" ] && test_mode || return 0
  : >"$STATE_DIR/test-paused-$1"
  sleep 3600 9>&- & TEST_SLEEP_PID=$!
  wait "$TEST_SLEEP_PID" || true
}

# journal_begin VER KIND TARGET PREDIR : keeps copies of the pin and sury list as they are now
journal_begin() {
  J_VER=$1; J_KIND=$2; J_TARGET=$3; J_PREDIR=$4; J_PHASE=begun; J_LIST_TOUCHED=0
  mkdir -p "$STATE_DIR/$J_VER"
  rm -f "$(journal_pinfile "$J_VER")" "$(journal_listfile "$J_VER")"
  J_PIN_EXISTED=0; J_LIST_EXISTED=0
  if [ -f "$(pin_file "$J_VER")" ]; then cp -p "$(pin_file "$J_VER")" "$(journal_pinfile "$J_VER")"; J_PIN_EXISTED=1; fi
  if [ -f "$SURY_LIST" ]; then cp -p "$SURY_LIST" "$(journal_listfile "$J_VER")"; J_LIST_EXISTED=1; fi
  journal_flush
  TXN_ACTIVE=1
  test_pause begun
}
journal_phase() { J_PHASE=$1; journal_flush; test_pause "$1"; }
journal_touch_list() { J_LIST_TOUCHED=1; journal_flush; }
journal_clear() { # VER
  rm -f "$(journal_file "$1")" "$(journal_file "$1").tmp" "$(journal_pinfile "$1")" "$(journal_listfile "$1")"
}

# restore the pin and the Sury source list to what they were when the journal was opened
journal_restore_sources() { # VER
  local ver=$1 jf lt
  jf=$(journal_file "$ver"); lt=$(jget "$jf" list_touched)
  if [ -f "$(journal_pinfile "$ver")" ]; then cp -p "$(journal_pinfile "$ver")" "$(pin_file "$ver")"; else rm -f "$(pin_file "$ver")"; fi
  if [ "$lt" = 1 ]; then
    if [ -f "$(journal_listfile "$ver")" ]; then cp -p "$(journal_listfile "$ver")" "$SURY_LIST"; else rm -f "$SURY_LIST"; fi
  fi
}

# recover_ver VER : undo an interrupted switch/rollback described by the journal. 0 = clean (journal removed)
recover_ver() {
  local ver=$1 jf phase kind predir
  jf=$(journal_file "$ver")
  [ -f "$jf" ] || return 0
  phase=$(jget "$jf" phase); kind=$(jget "$jf" kind); predir=$(jget "$jf" state_dir)
  say "recovering interrupted $kind of php$ver (phase: $phase)"
  if [ -n "$(dpkg --audit 2>&1)" ]; then
    say "    dpkg --audit is not empty: dpkg --configure -a"
    dpkg --configure -a >>"$LOG_FILE" 2>&1 || true
  fi
  case $phase in
    install|installed|rollback)
      case $predir in "$STATE_DIR/$ver/"[0-9]*) ;; *) echo "journal for php$ver has an unexpected state_dir '$predir'"; return 1 ;; esac
      do_rollback "$ver" "$predir" || { echo "rollback of php$ver from $predir failed (see $LOG_FILE)"; return 1; }
      if [ "$kind" = switch ]; then journal_restore_sources "$ver"; fi ;;
    *)
      journal_restore_sources "$ver"
      case $predir in "$STATE_DIR/$ver/"[0-9]*) rm -rf "$predir" ;; esac ;;
  esac
  journal_clear "$ver"
  say "    php$ver recovered"
  return 0
}

recover_all() { # -> 0 when nothing is left pending
  local d v rc=0
  for d in "$STATE_DIR"/*/; do
    v=${d%/}; v=${v##*/}
    valid_version "$v" || continue
    journal_exists "$v" || continue
    recover_ver "$v" || rc=1
  done
  return $rc
}
pending_versions() {
  local d v
  for d in "$STATE_DIR"/*/; do
    v=${d%/}; v=${v##*/}
    if valid_version "$v" && journal_exists "$v"; then printf '%s\n' "$v"; fi
  done
  return 0
}

# ---- traps ----------------------------------------------------------------
txn_abort() { # idempotent, non-reentrant: roll back what the journal says was started
  [ "$TXN_BUSY" = 0 ] || return 0
  TXN_BUSY=1
  trap '' INT TERM HUP
  if [ "$TXN_ACTIVE" = 1 ] && [ -n "$J_VER" ]; then
    printf 'clp-phpctl: interrupted, rolling back php%s\n' "$J_VER" >&2
    log WARN "interrupted: rolling back php$J_VER (phase $J_PHASE)"
    if recover_ver "$J_VER" >>"$LOG_FILE" 2>&1; then
      printf 'clp-phpctl: php%s rolled back\n' "$J_VER" >&2
    else
      printf 'clp-phpctl: rollback of php%s FAILED; run: clp-phpctl recover\n' "$J_VER" >&2
    fi
    TXN_ACTIVE=0
  fi
}
cli_sig() { # CODE
  local code=$1
  trap '' INT TERM HUP
  txn_abort
  exit "$code"
}
cli_exit() {
  local rc=$?
  trap '' INT TERM HUP
  if [ "$TXN_ACTIVE" = 1 ]; then
    txn_abort
    [ "$rc" -ne 0 ] || rc=1
  fi
  [ -z "$TEST_SLEEP_PID" ] || kill "$TEST_SLEEP_PID" 2>/dev/null || true
  [ -z "$PLAN_TMP" ] || rm -rf "$PLAN_TMP"
  exit "$rc"
}
cli_traps() {
  trap 'cli_sig 130' INT
  trap 'cli_sig 143' TERM
  trap 'cli_sig 129' HUP
  trap cli_exit EXIT
}
txn_end() { TXN_ACTIVE=0; }

recover_help() {
  cat <<'H'
Usage: clp-phpctl recover [--json]

Finishes the rollback of a switch/rollback that was interrupted without being able to clean up
(SIGKILL, out-of-memory kill, reboot). The journal is /var/lib/clp-phpctl/<ver>/pending.json;
`doctor` reports FAIL "interrupted switch" while one exists. If `dpkg --audit` is not empty,
`dpkg --configure -a` runs first. switch, rollback and the web helper run this automatically.
Exit codes: 0 nothing to do / recovered, 5 locked, 6 recovery failed.
H
}

cmd_recover() {
  local a
  for a in "$@"; do
    case $a in
      --json) JSON=1 ;;
      -h|--help) recover_help; return 0 ;;
      *) die "$EX_USAGE" "recover: unknown argument $a" ;;
    esac
  done
  require_root
  audit_begin recover "" "" 0
  take_lock
  cli_traps
  local pend
  pend=$(pending_versions | tr '\n' ' ')
  if [ -z "$pend" ]; then emit_result recover 1 0 "nothing to recover" ",\"recovered\":[]"; return 0; fi
  local out
  if out=$(recover_all 2>&1); then
    emit_result recover 1 0 "recovered php versions: $pend" ",\"recovered\":$(jarr_str $pend)"
    return 0
  fi
  emit_result recover 0 "$EX_ROLLBACK_FAILED" "recovery failed: $(printf '%s' "$out" | tr '\n' ' ')" ",\"pending\":$(jarr_str $(pending_versions))"
  return "$EX_ROLLBACK_FAILED"
}
