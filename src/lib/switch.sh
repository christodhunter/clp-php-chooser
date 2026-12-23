# switch.sh - `clp-phpctl switch` and `clp-phpctl rollback`
# shellcheck shell=bash

switch_help() {
  cat <<'H'
Usage: clp-phpctl switch <ver> <cloudpanel|sury|distro> [options]

Moves php<ver>* packages to another package source without touching php-common,
the CloudPanel repo/pin file or other PHP versions.
  --dry-run                       plan and simulate only. Runs in a private apt environment
                                  (temp dir): /etc/apt, the apt lists, dpkg and the keyring
                                  of the live system are not touched
  --accept-sury-key=<fingerprint> CLI only: accept a Sury archive key with this 40-hex
                                  fingerprint instead of the one pinned in lib/sury-key.fpr
  --yes                           do not ask for confirmation (required with --json)
  --allow-missing-ext=a,b         continue although these loaded extensions have no
                                  equivalent in the target source
  --i-know-the-panel-depends-on-this
                                  needed for 8.1 and 8.4 (CloudPanel itself uses them)
  --json                          machine-readable result
Every real switch is journalled (/var/lib/clp-phpctl/<ver>/pending.json) and rolls back on
SIGINT/SIGTERM/SIGHUP; after SIGKILL/reboot run `clp-phpctl recover`.
Steps: doctor -> save pre-state (packages, .debs, php.ini, pools) -> plan + apt-get -s ->
install -> restore php.ini -> verify; any failure after the install starts triggers an
automatic rollback. Exit codes: 0 ok / already there, 1 failed or aborted (system unchanged
or rolled back), 2 refused or doctor FAIL, 3 usage, 4 not root, 5 locked, 6 rollback failed.
H
}

rollback_help() {
  cat <<'H'
Usage: clp-phpctl rollback <ver> [--to <timestamp>] [--yes] [--json]

Reverts the last (or the given) switch of php<ver>: restores the previous pin state,
reinstalls the exact saved .deb versions, restores the saved php.ini files, restarts
php<ver>-fpm and verifies. Timestamps are the directory names under
/var/lib/clp-phpctl/<ver>/. Exit codes as for `switch`.
H
}

APT_ENV=(env DEBIAN_FRONTEND=noninteractive UCF_FORCE_CONFFOLD=1)
APT_OPTS=(-y --allow-downgrades -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef)

# ---- pre-state ---------------------------------------------------------------
save_prestate() { # VER PREDIR TARGET
  local ver=$1 d=$2 n v sapi path f arch esc cache
  mkdir -p "$d/ini" "$d/debs"
  installed_pkgs "$ver" >"$d/packages.tsv"
  php_modules "$ver" >"$d/extensions.txt"
  while IFS=$'\t' read -r sapi path; do cp -p "$path" "$d/ini/$sapi.php.ini"; done < <(sapi_inis "$ver")
  : >"$d/pools.md5"; : >"$d/pools.tsv"
  local dom lsn file
  while IFS=$'\t' read -r dom lsn file; do
    printf '%s\t%s\t%s\n' "$dom" "$lsn" "$file" >>"$d/pools.tsv"
  done < <(pools "$ver")
  md5sum "$PHP_ETC/$ver/fpm/pool.d/"*.conf >"$d/pools.md5" 2>/dev/null || true
  find "$PHP_ETC/$ver" -path '*conf.d/*' -type l -printf '%p -> %l\n' 2>/dev/null | sort >"$d/confd.txt" || true
  apt-cache policy $(cut -f1 "$d/packages.tsv") >"$d/policy.txt" 2>&1 || true
  installed_source "$ver" >"$d/source"
  if [ -f "$(pin_file "$ver")" ]; then cp -p "$(pin_file "$ver")" "$d/pin.pref"; else : >"$d/pin.none"; fi

  # keep the exact .debs so rollback does not depend on the old repo
  arch=$(dpkg --print-architecture)
  cache=/var/cache/apt/archives
  while IFS=$'\t' read -r n v; do
    esc=${v//:/%3a}
    f=""
    for f in "$cache/${n}_${esc}_${arch}.deb" "$cache/${n}_${esc}_all.deb"; do
      [ -f "$f" ] && break
      f=""
    done
    if [ -n "$f" ]; then
      cp -p "$f" "$d/debs/"
    else
      if ! (cd "$d/debs" && timeout --foreground -k 15 300 apt-get "${APT_NET[@]}" download "$n=$v" >>"$LOG_FILE" 2>&1); then
        echo "cannot save the installed package $n=$v (not downloadable from its current source); rollback would not be possible"
        return 1
      fi
    fi
  done <"$d/packages.tsv"
  local count
  count=$(find "$d/debs" -name '*.deb' | wc -l)
  if [ "$count" -ne "$(wc -l <"$d/packages.tsv")" ]; then
    echo "saved $count .debs but $(wc -l <"$d/packages.tsv") packages are installed"; return 1
  fi
  : >"$d/complete"
}

write_current() { # VER SOURCE PREDIR [EXTFILE]
  local ver=$1 src=$2 d=$3 cj="$STATE_DIR/$ver/current.json" extfile=${4:-$3/extensions.txt}
  mkdir -p "$STATE_DIR/$ver/$(basename "$d")/post"
  local sapi path
  while IFS=$'\t' read -r sapi path; do cp -p "$path" "$d/post/$sapi.php.ini"; done < <(sapi_inis "$ver")
  {
    printf '{\n'
    printf '  "version": %s,\n' "$(jstr "$ver")"
    printf '  "source": %s,\n' "$(jstr "$src")"
    printf '  "state_dir": %s,\n' "$(jstr "$d")"
    printf '  "updated": %s,\n' "$(jstr "$(date '+%Y-%m-%d %H:%M:%S')")"
    printf '  "ext_file": %s,\n' "$(jstr "$extfile")"
    printf '  "fpm_ini_md5": %s,\n' "$(jstr "$(md5sum "$PHP_ETC/$ver/fpm/php.ini" 2>/dev/null | cut -d' ' -f1)")"
    printf '  "cli_ini_md5": %s\n' "$(jstr "$(md5sum "$PHP_ETC/$ver/cli/php.ini" 2>/dev/null | cut -d' ' -f1)")"
    printf '}\n'
  } >"$cj"
}

restore_inis() { # VER PREDIR
  local ver=$1 d=$2 sapi path
  while IFS=$'\t' read -r sapi path; do
    if [ -f "$d/ini/$sapi.php.ini" ] && ! cmp -s "$d/ini/$sapi.php.ini" "$path"; then
      cp -p "$d/ini/$sapi.php.ini" "$path" || return 1
      say "    restored $path"
    fi
  done < <(sapi_inis "$ver")
}

# finish_php VER : dedupe ini, test fpm config, restart fpm
finish_php() {
  local ver=$1 w
  undedupe_ini "$ver"
  dedupe_ini "$ver"
  w=$(ini_warnings "$ver")
  if [ -n "$w" ]; then echo "PHP reports extension load problems: $w"; return 1; fi
  "/usr/sbin/php-fpm$ver" -t >>"$LOG_FILE" 2>&1 || { echo "php-fpm$ver -t failed"; return 1; }
  systemctl reset-failed "php$ver-fpm" >>"$LOG_FILE" 2>&1 || true
  systemctl restart "php$ver-fpm" >>"$LOG_FILE" 2>&1 || { echo "restarting php$ver-fpm failed"; return 1; }
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do fpm_active "$ver" && return 0; sleep 1; done
  echo "php$ver-fpm did not become active"; return 1
}

# verify VER PREDIR EXPECTED_SOURCE(or "") -> prints problems, returns 1 when any
verify_state() {
  local ver=$1 d=$2 want=$3 extfile=${4:-$2/extensions.txt} bad=0 dom lsn file m extras="" out src i ok
  for i in 1 2 3 4 5; do
    ok=1
    while IFS=$'\t' read -r dom lsn file; do
      [ -n "$dom" ] || continue
      listen_ok "$lsn" || ok=0
    done <"$d/pools.tsv"
    [ $ok -eq 1 ] && break
    sleep 1
  done
  while IFS=$'\t' read -r dom lsn file; do
    [ -n "$dom" ] || continue
    listen_ok "$lsn" || { echo "pool $dom on $lsn does not answer"; bad=1; }
  done <"$d/pools.tsv"
  if [ -s "$d/pools.md5" ] && ! md5sum -c --quiet "$d/pools.md5" >/dev/null 2>&1; then echo "pool file(s) changed: $(md5sum -c "$d/pools.md5" 2>/dev/null | grep -v ': OK$' | tr '\n' ' ')"; bad=1; fi
  local now; now=$(php_modules "$ver")
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    printf '%s\n' "$now" | grep -qx "$m" || { echo "extension $m is no longer loaded"; bad=1; }
  done <"$extfile"
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    grep -qx "$m" "$d/extensions.txt" || extras+="$m "
  done <<<"$now"
  [ -z "$extras" ] || { say "    new extensions (allowed): $extras"; EXTRA_EXTS="$extras"; }
  fpm_active "$ver" || { echo "php$ver-fpm is not active"; bad=1; }
  if out=$(ini_warnings "$ver") && [ -n "$out" ]; then echo "load warnings: $out"; bad=1; fi
  if out=$(panel_healthy); then :; else echo "$out"; bad=1; fi
  out=$(dpkg --audit 2>&1 || true); [ -z "$out" ] || { echo "dpkg --audit: $out"; bad=1; }
  apt-get check >/dev/null 2>&1 || { echo "apt-get check failed"; bad=1; }
  if [ -n "$want" ]; then
    src=$(installed_source "$ver")
    [ "$src" = "$want" ] || { echo "php$ver packages come from '$src', expected '$want'"; bad=1; }
  fi
  return $bad
}

# ---- rollback ----------------------------------------------------------------
# do_rollback VER PREDIR -> 0 on success
do_rollback() {
  local ver=$1 d=$2 n v debs=() rm_args=() cur
  [ -f "$d/complete" ] || { echo "saved state $d is incomplete"; return 1; }
  # pin back to what it was
  if [ -f "$d/pin.pref" ]; then cp -p "$d/pin.pref" "$(pin_file "$ver")"; else rm -f "$(pin_file "$ver")"; fi
  while IFS=$'\t' read -r n v; do
    debs+=("$(ls "$d"/debs/"${n}"_*.deb | head -n1)")
  done <"$d/packages.tsv"
  while IFS=$'\t' read -r n v; do
    grep -q "^${n}	" "$d/packages.tsv" || rm_args+=("$n-")
  done < <(installed_pkgs "$ver")
  say "    reinstalling ${#debs[@]} saved packages${rm_args:+ and removing ${#rm_args[@]} added ones}"
  if [ -n "$(dpkg --audit 2>&1)" ]; then dpkg --configure -a >>"$LOG_FILE" 2>&1 || true; fi
  timeout --foreground -k 30 1500 "${APT_ENV[@]}" apt-get install "${APT_OPTS[@]}" "${APT_NET[@]}" "${debs[@]}" "${rm_args[@]+"${rm_args[@]}"}" >>"$LOG_FILE" 2>&1 \
    || { echo "apt-get install of the saved packages failed (see $LOG_FILE)"; return 1; }
  restore_inis "$ver" "$d" || return 1
  finish_php "$ver" || return 1
  EXTRA_EXTS=""
  verify_state "$ver" "$d" "$(cat "$d/source")" || return 1
  write_current "$ver" "$(cat "$d/source")" "$d"
  : >"$d/rolled_back"
  return 0
}

# ---- switch ------------------------------------------------------------------
cmd_switch() {
  local ver="" target="" dry=0 yes=0 allow="" critok=0 a
  for a in "$@"; do
    case $a in
      --json) JSON=1 ;;
      --dry-run) dry=1 ;;
      --yes|-y) yes=1 ;;
      --allow-missing-ext=*) allow=${a#*=} ;;
      --i-know-the-panel-depends-on-this) critok=1 ;;
      --accept-sury-key=*) SURY_ACCEPT_FPR=$(printf '%s' "${a#*=}" | tr -d ' ' | tr 'a-f' 'A-F'); [[ $SURY_ACCEPT_FPR =~ ^[0-9A-F]{40}$ ]] || die "$EX_USAGE" "--accept-sury-key needs the full 40-hex fingerprint" ;;
      -h|--help) switch_help; return 0 ;;
      -*) die "$EX_USAGE" "switch: unknown option $a" ;;
      *) if [ -z "$ver" ]; then ver=$a; elif [ -z "$target" ]; then target=$a; else die "$EX_USAGE" "switch: too many arguments"; fi ;;
    esac
  done
  [ -n "$ver" ] && [ -n "$target" ] || die "$EX_USAGE" "usage: clp-phpctl switch <ver> <cloudpanel|sury|distro> [options]"
  valid_version "$ver" || die "$EX_USAGE" "invalid PHP version '$ver' (expected like 8.3)"
  case $target in cloudpanel|sury|distro) ;; *) die "$EX_USAGE" "unknown source '$target' (cloudpanel|sury|distro)" ;; esac
  [ -d "$PHP_ETC/$ver" ] || die "$EX_USAGE" "$PHP_ETC/$ver does not exist"
  require_root
  audit_begin "$([ $dry -eq 1 ] && echo plan || echo switch)" "$ver" "$target" "$dry"
  if is_critical "$ver" && [ $critok -ne 1 ]; then
    die "$EX_REFUSED" "php$ver is used by CloudPanel itself: $(critical_reason "$ver"). Switching it can break CloudPanel. Re-run with --i-know-the-panel-depends-on-this if you really want this."
  fi
  if [ "$JSON" -eq 1 ] && [ $dry -eq 0 ] && [ $yes -eq 0 ]; then die "$EX_USAGE" "--json requires --yes (no interactive prompt)"; fi
  take_lock
  cli_traps
  mkdir -p "$STATE_DIR/$ver"
  if [ $dry -eq 1 ]; then
    if [ -n "$(pending_versions)" ]; then
      die "$EX_REFUSED" "an interrupted switch is pending ($(pending_versions | tr '\n' ' ')): run clp-phpctl recover first"
    fi
  else
    if ! rec=$(recover_all 2>&1); then
      die "$EX_ROLLBACK_FAILED" "an earlier interrupted switch could not be recovered ($(printf '%s' "$rec" | tr '\n' ' ')); run clp-phpctl recover and check $LOG_FILE"
    fi
    [ -z "$rec" ] || say "$rec"
  fi
  log INFO "switch $ver $target dry=$dry allow=$allow"

  local cur rec
  cur=$(installed_source "$ver")
  [ "$cur" != none ] || die "$EX_FAIL" "php$ver packages are not installed"
  if [ "$cur" = "$target" ]; then
    emit_result switch 1 0 "php$ver already uses $target: nothing to do" ",\"version\":$(jstr "$ver"),\"target\":$(jstr "$target"),\"noop\":true"
    return 0
  fi

  step "doctor (pre-flight)"
  doctor_run 0
  if [ $DOCTOR_WORST -ge 2 ]; then
    local r fails=""
    for r in "${DOCTOR_RESULTS[@]}"; do case $r in *"|FAIL|"*) fails+="${r%%|*}: ${r##*|} ; " ;; esac; done
    emit_result switch 0 "$EX_REFUSED" "doctor reports FAIL, aborting: $fails" ",\"version\":$(jstr "$ver"),\"target\":$(jstr "$target")"
    return "$EX_REFUSED"
  fi

  local ts predir work
  ts=$(ts_now)
  predir="$STATE_DIR/$ver/$ts"
  SURY_CREATED=0
  if [ $dry -eq 0 ]; then
    local fsmsg
    if ! fsmsg=$(free_space_check); then emit_result switch 0 "$EX_FAIL" "$fsmsg" ",\"version\":$(jstr "$ver"),\"target\":$(jstr "$target"),\"changed\":false"; return "$EX_FAIL"; fi
  fi

  abort_plan() { # message : undo planning-time changes (journal restores pin/list/state dir; dry run only drops the temp dir)
    local msg=$1
    if [ $dry -eq 1 ]; then
      [ -z "$PLAN_TMP" ] || rm -rf "$PLAN_TMP"; PLAN_TMP=""
    else
      recover_ver "$ver" >/dev/null 2>&1 || true
      txn_end
    fi
    emit_result switch 0 "$EX_FAIL" "$msg" ",\"version\":$(jstr "$ver"),\"target\":$(jstr "$target"),\"changed\":false"
  }

  local err
  if [ $dry -eq 1 ]; then
    # isolated apt environment: nothing below touches /etc/apt, the live lists, dpkg or the keyring
    plan_env_init "$ver" "$target" || { abort_plan "cannot create the private plan environment"; return "$EX_FAIL"; }
    work=$PLAN_TMP/work; mkdir -p "$work"
    test_pause plan_env
  else
    work=$predir
    journal_begin "$ver" switch "$target" "$predir"
    step "saving pre-state to $predir (packages, .debs, php.ini, pools)"
    mkdir -p "$work"
    if ! err=$(save_prestate "$ver" "$predir" "$target"); then abort_plan "$err"; return "$EX_FAIL"; fi
    journal_phase prestate
  fi

  step "planning php$ver: $cur -> $target"
  if [ "$target" = sury ]; then
    if [ $dry -eq 0 ]; then journal_phase sources; journal_touch_list; fi
    if ! setup_sury; then abort_plan "Sury setup failed: $SURY_ERR"; return "$EX_FAIL"; fi
  fi
  [ $dry -eq 1 ] || journal_phase pin
  if ! err=$(write_pin "$ver" "$target"); then abort_plan "$err"; return "$EX_FAIL"; fi
  test_pause pin_written
  if [ "$target" != cloudpanel ] || [ "$SURY_CREATED" = 1 ] || [ -f "${SURY_LIST_OUT:-$SURY_LIST}" ]; then
    apt_update || { abort_plan "apt-get update failed (see $LOG_FILE)"; return "$EX_FAIL"; }
  fi
  if [ "$target" != cloudpanel ]; then
    local cand
    cand=$(policy_tsv "php$ver-fpm" | head -n1 | cut -f3,4)
    if ! any_host_matches "$(printf '%s' "$cand" | cut -f2)" "$target"; then
      abort_plan "the $target source has no php$ver-fpm for this architecture/codename ($(dpkg --print-architecture)/$(. /etc/os-release; echo "${VERSION_CODENAME:-?}")); candidate is '${cand:-none}'"
      return "$EX_FAIL"
    fi
  fi
  local rc=0
  build_plan "$ver" "$target" "$work" "$allow" || rc=$?
  if [ $rc -eq 1 ]; then
    abort_plan "extensions without an equivalent in $target: $(tr '\n' ' ' <"$work/missing.list")(use --allow-missing-ext=a,b to continue without them)"
    return "$EX_FAIL"
  elif [ $rc -ne 0 ]; then abort_plan "planning failed"; return "$EX_FAIL"; fi

  local args=() p
  while IFS= read -r p; do [ -n "$p" ] && args+=("$p"); done <"$work/install.list"
  while IFS= read -r p; do [ -n "$p" ] && args+=("$p-"); done <"$work/remove.list"
  step "simulating: apt-get -s install ${#args[@]} package arguments"
  if ! apt-get -s "${APT_NET[@]}" install --allow-downgrades "${args[@]}" >"$work/simulation.txt" 2>&1; then
    abort_plan "apt-get -s install failed: $(tail -n3 "$work/simulation.txt" | tr '\n' ' ')"; return "$EX_FAIL"
  fi
  local reasons
  if ! reasons=$(check_simulation "$ver" "$work/simulation.txt" "$work/remove.list"); then
    abort_plan "simulation rejected: $(printf '%s' "$reasons" | tr '\n' ';')"; return "$EX_FAIL"
  fi
  local ninst nremv
  ninst=$(grep -c '^Inst ' "$work/simulation.txt" || true); nremv=$(grep -c '^Remv ' "$work/simulation.txt" || true)
  say "    plan: $ninst installs/changes, $nremv removals (only php$ver packages), extensions: $(wc -l <"$work/extmap.txt") mapped"
  if [ $dry -eq 0 ]; then cp "$work/extmap.txt" "$work/simulation.txt" "$predir/" 2>/dev/null || true; fi
  grep -vxFf "$work/dropped.list" "$work/extensions.txt" >"$work/extensions.expected" 2>/dev/null || cp "$work/extensions.txt" "$work/extensions.expected" 2>/dev/null || true
  if [ -s "$work/dropped.list" ]; then warn "extensions dropped (not part of CloudPanel builds): $(tr '\n' ' ' <"$work/dropped.list")"; fi
  [ -z "$allow" ] || warn "continuing without extensions: $allow"

  if [ $dry -eq 1 ]; then
    local extra
    extra=",\"version\":$(jstr "$ver"),\"from\":$(jstr "$cur"),\"target\":$(jstr "$target"),\"dry_run\":true,\"changed\":false,\"install\":$(jarr_str $(cat "$work/install.list")),\"remove\":$(jarr_str $(cat "$work/remove.list")),\"inst_actions\":$ninst,\"remv_actions\":$nremv"
    if [ "$JSON" -eq 0 ]; then
      printf 'Extension mapping:\n'; sed 's/^/  /' "$work/extmap.txt"
      printf 'Packages (install/change): %s\n' "$(tr '\n' ' ' <"$work/install.list")"
      [ ! -s "$work/remove.list" ] || printf 'Packages to remove: %s\n' "$(tr '\n' ' ' <"$work/remove.list")"
    fi
    rm -rf "$PLAN_TMP"; PLAN_TMP=""
    emit_result switch 1 0 "dry run OK: php$ver could be switched $cur -> $target" "$extra"
    return 0
  fi

  if [ $yes -eq 0 ]; then
    if [ -t 0 ]; then
      local ans; read -r -p "Switch php$ver from $cur to $target now? [y/N] " ans
      [ "$ans" = y ] || [ "$ans" = Y ] || { abort_plan "cancelled by the user"; return "$EX_FAIL"; }
    else
      abort_plan "not confirmed (use --yes)"; return "$EX_FAIL"
    fi
  fi

  # ---- point of no return: everything below rolls back on failure (and on SIGTERM/SIGINT/SIGHUP) ----
  step "installing php$ver packages from $target"
  EXTRA_EXTS=""
  journal_phase install
  local why="" okrun=1
  timeout --foreground -k 30 1500 "${APT_ENV[@]}" apt-get install "${APT_OPTS[@]}" "${APT_NET[@]}" "${args[@]}" >>"$LOG_FILE" 2>&1 || { why="apt-get install failed (see $LOG_FILE)"; okrun=0; }
  [ $okrun -eq 0 ] || journal_phase installed
  if [ $okrun -eq 1 ] && test_flag CLP_PHPCTL_TEST_FAIL_AFTER_INSTALL; then why="test hook CLP_PHPCTL_TEST_FAIL_AFTER_INSTALL"; okrun=0; fi
  if [ $okrun -eq 1 ]; then
    step "restoring php.ini files and de-duplicating extension lines"
    restore_inis "$ver" "$predir" >"$predir/step.out" 2>&1 || okrun=0
    why=$(cat "$predir/step.out")
  fi
  if [ $okrun -eq 1 ]; then finish_php "$ver" >"$predir/step.out" 2>&1 || okrun=0; why=$(cat "$predir/step.out"); fi
  if [ $okrun -eq 1 ]; then
    step "verifying"
    verify_state "$ver" "$predir" "$target" "$predir/extensions.expected" >"$predir/step.out" 2>&1 || okrun=0
    why=$(cat "$predir/step.out")
  fi

  if [ $okrun -eq 0 ]; then
    warn "switch failed: $(printf '%s' "$why" | tr '\n' ' ')"
    step "automatic rollback to the saved state"
    if rb=$(recover_ver "$ver" 2>&1); then
      txn_end
      emit_result switch 0 "$EX_FAIL" "switch failed and was rolled back: $(printf '%s' "$why" | tr '\n' ' ')" \
        ",\"version\":$(jstr "$ver"),\"target\":$(jstr "$target"),\"rolled_back\":true,\"state_dir\":$(jstr "$predir")"
      return "$EX_FAIL"
    fi
    txn_end   # the journal stays: `clp-phpctl recover` retries, doctor reports FAIL
    emit_result switch 0 "$EX_ROLLBACK_FAILED" "switch failed ($(printf '%s' "$why" | tr '\n' ' ')) and the automatic rollback ALSO failed: $(printf '%s' "$rb" | tr '\n' ' '). Manual action needed (clp-phpctl recover); saved state: $predir" \
      ",\"version\":$(jstr "$ver"),\"target\":$(jstr "$target"),\"rolled_back\":false,\"state_dir\":$(jstr "$predir")"
    return "$EX_ROLLBACK_FAILED"
  fi

  write_current "$ver" "$target" "$predir" "$predir/extensions.expected"
  : >"$predir/switched"
  printf '%s\n' "$target" >"$predir/target"
  journal_clear "$ver"; txn_end
  auto_prune "$ver"
  emit_result switch 1 0 "php$ver now uses $target (build $(fpm_pkg_version "$ver"))${EXTRA_EXTS:+; new extensions: $EXTRA_EXTS}" \
    ",\"version\":$(jstr "$ver"),\"from\":$(jstr "$cur"),\"target\":$(jstr "$target"),\"build\":$(jstr "$(fpm_pkg_version "$ver")"),\"new_extensions\":$(jstr "${EXTRA_EXTS:-}"),\"rolled_back\":false,\"state_dir\":$(jstr "$predir")"
  return 0
}

cmd_rollback() {
  local ver="" to="" a
  while [ $# -gt 0 ]; do
    a=$1; shift
    case $a in
      --json) JSON=1 ;;
      --yes|-y) ;;
      --to) to=${1:-}; [ -n "$to" ] || die "$EX_USAGE" "--to needs a timestamp"; shift ;;
      --to=*) to=${a#*=} ;;
      -h|--help) rollback_help; return 0 ;;
      -*) die "$EX_USAGE" "rollback: unknown option $a" ;;
      *) [ -z "$ver" ] && ver=$a || die "$EX_USAGE" "rollback: too many arguments" ;;
    esac
  done
  [ -n "$ver" ] || die "$EX_USAGE" "usage: clp-phpctl rollback <ver> [--to <timestamp>]"
  valid_version "$ver" || die "$EX_USAGE" "invalid PHP version '$ver'"
  require_root
  audit_begin rollback "$ver" "" 0
  take_lock
  cli_traps
  local d="" t rec
  if ! rec=$(recover_all 2>&1); then
    die "$EX_ROLLBACK_FAILED" "an earlier interrupted switch could not be recovered ($(printf '%s' "$rec" | tr '\n' ' ')); run clp-phpctl recover"
  fi
  if [ -n "$rec" ]; then
    # the interrupted switch was just undone; rolling back "the last switch" now would undo an older one
    say "$rec"
    emit_result rollback 1 0 "an interrupted switch of php$ver was recovered; nothing else was rolled back (run rollback again if you still want to undo the previous switch)" ",\"version\":$(jstr "$ver"),\"recovered\":true"
    return 0
  fi
  if [ -n "$to" ]; then
    d="$STATE_DIR/$ver/$to"
    [ -f "$d/complete" ] || die "$EX_REFUSED" "no saved state $d"
  else
    for t in $(ls -1 "$STATE_DIR/$ver" 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}$' | sort -r); do
      if [ -f "$STATE_DIR/$ver/$t/complete" ] && [ ! -f "$STATE_DIR/$ver/$t/rolled_back" ]; then d="$STATE_DIR/$ver/$t"; break; fi
    done
    [ -n "$d" ] || die "$EX_REFUSED" "nothing to roll back for php$ver (no saved pre-switch state)"
  fi
  step "rolling php$ver back to the state saved in $d"
  local rb
  journal_begin "$ver" rollback "" "$d"
  journal_phase rollback
  if rb=$(do_rollback "$ver" "$d" 2>&1); then
    journal_clear "$ver"; txn_end
    auto_prune "$ver"
    emit_result rollback 1 0 "php$ver restored to $(cat "$d/source") (state $(basename "$d"))" \
      ",\"version\":$(jstr "$ver"),\"source\":$(jstr "$(cat "$d/source")"),\"state_dir\":$(jstr "$d")"
    return 0
  fi
  txn_end
  emit_result rollback 0 "$EX_ROLLBACK_FAILED" "rollback failed: $(printf '%s' "$rb" | tr '\n' ' ')" ",\"version\":$(jstr "$ver"),\"state_dir\":$(jstr "$d")"
  return "$EX_ROLLBACK_FAILED"
}
