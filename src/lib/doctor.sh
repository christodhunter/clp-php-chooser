# doctor.sh - `clp-phpctl doctor`
# shellcheck shell=bash

doctor_help() {
  cat <<'H'
Usage: clp-phpctl doctor [--json] [--fix-safe]

Health checks, each PASS / WARN / FAIL. Read-only with one exception: on the very first run it records the
SHA-256 of CloudPanel's pin file in /var/lib/clp-phpctl/cloudpanel-pref.sha256 (root-only baseline, trust on
first use) so later runs can tell whether that file changed. Nothing else is written (--fix-safe aside):
  dpkg --audit, apt-get check, CloudPanel pin file unchanged (hash recorded on first run),
  clp-phpctl pin sanity, php-common from CloudPanel, per PHP version: fpm unit active,
  pool ports answering, php-fpmX -t, php.ini unchanged since the last switch, extension
  parity with the pre-switch list, panel health (clp-nginx, clp-php-fpm, HTTPS 302),
  and that `apt-get -s upgrade` would not flip a switched version back.
--fix-safe  only restarts inactive php-fpm units (and says so).
Exit codes: 0 all PASS, 1 at least one WARN, 2 at least one FAIL.
H
}

DOCTOR_RESULTS=()
DOCTOR_FIXED=()
DOCTOR_WORST=0

chk() { # chk ID LEVEL MESSAGE
  DOCTOR_RESULTS+=("$1|$2|$3")
  case $2 in WARN) [ $DOCTOR_WORST -ge 1 ] || DOCTOR_WORST=1 ;; FAIL) DOCTOR_WORST=2 ;; esac
  log CHECK "$1 $2 $3"
}

doctor_run() { # doctor_run FIXSAFE(0/1)  -> fills DOCTOR_RESULTS, DOCTOR_WORST
  local fix=$1 ver out n pv
  DOCTOR_RESULTS=(); DOCTOR_FIXED=(); DOCTOR_WORST=0
  mkdir -p "$STATE_DIR"

  # dpkg / apt consistency
  out=$(dpkg --audit 2>&1 || true)
  if [ -z "$out" ]; then chk dpkg_audit PASS "dpkg --audit is clean"; else chk dpkg_audit FAIL "dpkg --audit reports problems: $(printf '%s' "$out" | head -n3 | tr '\n' ' ')"; fi
  if out=$(apt-get check 2>&1); then chk apt_check PASS "apt-get check is clean"; else chk apt_check FAIL "apt-get check failed: $(printf '%s' "$out" | tail -n2 | tr '\n' ' ')"; fi

  # interrupted switch (journal left behind by SIGKILL / OOM / reboot)
  local pv_pending
  pv_pending=$(pending_versions | tr '\n' ' ')
  if [ -z "$pv_pending" ]; then chk journal PASS "no interrupted switch"
  else
    for pv in $pv_pending; do chk "interrupted_$pv" FAIL "interrupted switch for $pv (journal $(journal_file "$pv")); run: clp-phpctl recover"; done
  fi

  # disk used by saved pre-switch states (each switch keeps its .debs and php.ini copies)
  local skb wmb
  skb=$(state_usage_kb); skb=${skb:-0}; wmb=$(conf_warn_mb)
  if [ $((skb / 1024)) -gt "$wmb" ]; then
    chk state_disk WARN "saved states use $((skb / 1024)) MB in $STATE_DIR (warn above $wmb MB): run clp-phpctl prune [--keep N] --dry-run"
  else
    chk state_disk PASS "saved states use $((skb / 1024)) MB in $STATE_DIR (warn above $wmb MB)"
  fi

  # Sury trust: legacy keyring package trusts the key for every repository
  if dpkg-query -W -f '${db:Status-Abbrev}' debsuryorg-archive-keyring 2>/dev/null | grep -q '^ii' || [ -f /etc/apt/trusted.gpg.d/debsuryorg-archive.gpg ]; then
    chk sury_legacy_key WARN "the legacy package debsuryorg-archive-keyring is installed: it trusts the Sury key for ALL apt sources (trusted.gpg.d). clp-phpctl uses its own signed-by key now; after checking nothing else needs it, remove it with: apt-get purge debsuryorg-archive-keyring (purge, so the conffile /etc/apt/trusted.gpg.d/debsuryorg-archive.gpg goes too)"
  elif [ -f "$SURY_LIST" ] && grep -q "$SURY_LEGACY_KEYRING" "$SURY_LIST" 2>/dev/null; then
    chk sury_legacy_key WARN "$SURY_LIST still references the legacy keyring; the next switch to sury rewrites it with the verified signed-by key"
  fi

  # CloudPanel pin file untouched
  if [ -f "$CP_PREF" ]; then
    local cur saved
    cur=$(sha256sum "$CP_PREF" | cut -d' ' -f1)
    if [ -f "$STATE_DIR/cloudpanel-pref.sha256" ]; then
      saved=$(cut -d' ' -f1 "$STATE_DIR/cloudpanel-pref.sha256")
      if [ "$cur" = "$saved" ]; then chk cp_pin_unchanged PASS "CloudPanel pin file matches the saved hash"
      else chk cp_pin_unchanged FAIL "CloudPanel pin file changed since first run (hash mismatch)"; fi
    else
      printf '%s  %s\n' "$cur" "$CP_PREF" >"$STATE_DIR/cloudpanel-pref.sha256"
      chk cp_pin_unchanged PASS "CloudPanel pin file hash recorded on first run"
    fi
  else
    chk cp_pin_unchanged FAIL "CloudPanel pin file $CP_PREF is missing"
  fi

  # our pins
  local f pv pkgline other="" pinbad=""
  for f in "$PREF_DIR"/*; do
    [ -f "$f" ] || continue
    [ "$f" = "$CP_PREF" ] && continue
    n=${f##*/}
    case $n in
      10-clp-phpctl-*.pref)
        pv=${n#10-clp-phpctl-}; pv=${pv%.pref}
        pkgline=$(sed -n 's/^Package: *//p' "$f" | sort -u | tr '\n' ' ')
        if [ ! -d "$PHP_ETC/$pv" ]; then pinbad+="$n (no $PHP_ETC/$pv) "; fi
        if [ "$(printf '%s' "$pkgline" | tr -d ' ')" != "php$pv*" ]; then pinbad+="$n (Package line: $pkgline) "; fi ;;
      *) if grep -qE '^Package:.*php' "$f" 2>/dev/null; then other+="$n "; fi ;;
    esac
  done
  if [ -z "$pinbad" ] && [ -z "$other" ]; then chk pin_overlap PASS "no stray or overlapping pin files"
  else chk pin_overlap WARN "unexpected pins: ${pinbad}${other:+other files touching php: $other}"; fi

  # php-common from CloudPanel
  local pc pcrow pch
  pcrow=$(policy_tsv php-common | head -n1)
  pc=$(printf '%s' "$pcrow" | cut -f2); pch=$(printf '%s' "$pcrow" | cut -f5)
  if [ -n "$pc" ] && [ "$pc" != "(none)" ]; then
    if [ "$(detect_source "$pc" "$pch")" = cloudpanel ]; then chk php_common PASS "php-common $pc comes from CloudPanel"
    else chk php_common FAIL "php-common $pc does not come from CloudPanel"; fi
  else
    chk php_common FAIL "php-common is not installed"
  fi

  # per version
  local upg
  upg=$(upgrade_sim_file)
  for ver in $(php_versions); do
    [ -n "$(installed_pkgs "$ver")" ] || { chk "php$ver" WARN "/etc/php/$ver exists but no php$ver packages are installed"; continue; }
    if fpm_active "$ver"; then
      chk "fpm_$ver" PASS "php$ver-fpm is active"
    elif [ ! -x "/usr/sbin/php-fpm$ver" ]; then
      chk "fpm_$ver" WARN "php$ver-fpm is not installed"
    elif [ "$fix" = 1 ] && systemctl restart "php$ver-fpm" 2>/dev/null && fpm_active "$ver"; then
      DOCTOR_FIXED+=("restarted php$ver-fpm"); chk "fpm_$ver" PASS "php$ver-fpm was inactive and has been restarted (--fix-safe)"
    else
      chk "fpm_$ver" FAIL "php$ver-fpm is not active"
    fi
    local dom lsn pfile down=""
    while IFS=$'\t' read -r dom lsn pfile; do
      [ -n "$dom" ] || continue
      listen_ok "$lsn" || down+="$dom($lsn) "
    done < <(pools "$ver")
    if [ -z "$down" ]; then chk "ports_$ver" PASS "all pool listeners of php$ver answer"
    else chk "ports_$ver" FAIL "pool listeners not answering: $down"; fi
    if [ -x "/usr/sbin/php-fpm$ver" ]; then
      if out=$("/usr/sbin/php-fpm$ver" -t 2>&1); then chk "fpmtest_$ver" PASS "php-fpm$ver -t OK"
      else chk "fpmtest_$ver" FAIL "php-fpm$ver -t failed: $(printf '%s' "$out" | tail -n2 | tr '\n' ' ')"; fi
    fi
    # switched version checks
    local cj="$STATE_DIR/$ver/current.json"
    if [ -f "$cj" ]; then
      local want_fpm want_cli have_fpm have_cli extfile warnexts=""
      want_fpm=$(jget "$cj" fpm_ini_md5); want_cli=$(jget "$cj" cli_ini_md5)
      have_fpm=$(md5sum "$PHP_ETC/$ver/fpm/php.ini" 2>/dev/null | cut -d' ' -f1)
      have_cli=$(md5sum "$PHP_ETC/$ver/cli/php.ini" 2>/dev/null | cut -d' ' -f1)
      if [ "$want_fpm" = "$have_fpm" ] && [ "$want_cli" = "$have_cli" ]; then chk "ini_$ver" PASS "php.ini files match the copies saved after the last switch"
      else chk "ini_$ver" WARN "php$ver php.ini differs from the copy saved after the last switch (reset by a package upgrade, or edited since)"; fi
      extfile=$(jget "$cj" ext_file)
      if [ -f "$extfile" ]; then
        local m
        while IFS= read -r m; do
          [ -n "$m" ] || continue
          php_modules "$ver" | grep -qx "$m" || warnexts+="$m "
        done <"$extfile"
        if [ -z "$warnexts" ]; then chk "ext_$ver" PASS "extension list is a superset of the pre-switch list"
        else chk "ext_$ver" WARN "extensions missing versus pre-switch list: $warnexts"; fi
      fi
      # would an upgrade flip it back?
      local want_src flips
      want_src=$(jget "$cj" source)
      flips=""
      while IFS= read -r line; do
        local ipkg inew iname
        ipkg=$(printf '%s' "$line" | awk '{print $2}')
        case $ipkg in "php$ver"|"php$ver-"*) ;; *) continue ;; esac
        inew=$(printf '%s' "$line" | sed -n 's/^Inst [^ ]* \[[^]]*\] (\([^ ]*\) .*/\1/p')
        [ -n "$inew" ] || continue
        if [ -n "$want_src" ] && [ "$want_src" != cloudpanel ]; then
          case $want_src in
            sury) case $inew in *debsuryorg*|*sury*) ;; *) flips+="$ipkg->$inew " ;; esac ;;
            distro) case $inew in *+clp*|*debsuryorg*) flips+="$ipkg->$inew " ;; esac ;;
          esac
        else
          case $inew in *debsuryorg*|*sury*) flips+="$ipkg->$inew " ;; esac
        fi
      done < <(grep -E "^Inst " "$upg" || true)
      if [ -z "$flips" ]; then chk "upgrade_$ver" PASS "apt-get -s upgrade would not change php$ver away from ${want_src:-its source}"
      else chk "upgrade_$ver" FAIL "apt-get -s upgrade would flip php$ver: $flips"; fi
    fi
  done
  rm -f "$upg"; UPGRADE_SIM=""

  # web add-on patcher (menu link + nginx block); only when installed
  if [ -x /usr/local/sbin/clp-phpctl-patcher ]; then
    local pj pst plive prs
    pj=$(/usr/local/sbin/clp-phpctl-patcher status --json 2>/dev/null || true)
    pst=$(printf '%s' "$pj" | sed -n 's/^{"state":"\([^"]*\)".*/\1/p')
    prs=$(printf '%s' "$pj" | sed -n 's/^{"state":"[^"]*","reason":"\([^"]*\)".*/\1/p')
    plive=$(printf '%s' "$pj" | sed -n 's/.*"live":"\([^"]*\)".*/\1/p')
    if [ "$pst" = paused ]; then chk patcher WARN "patcher paused: ${prs:-no reason recorded} (PHP Sources link/nginx block may be missing; see /var/log/clp-phpctl-patcher.log)"
    elif [ "$pst" = applied ] && [ "$plive" = applied ]; then chk patcher PASS "patcher applied: menu link and nginx block present"
    elif [ "$pst" = applied ]; then chk patcher WARN "patcher state is applied but the files are $plive (link or nginx block missing); run: clp-phpctl-patcher apply"
    else chk patcher WARN "patcher state ${pst:-unknown} (live: ${plive:-unknown}): menu link/nginx block not applied; run: clp-phpctl-patcher apply"; fi
  fi

  # panel
  if out=$(panel_healthy); then chk panel PASS "panel healthy (clp-nginx, clp-php-fpm active; $PANEL_URL answers)"
  else chk panel FAIL "panel unhealthy: $out"; fi
  return 0
}

doctor_print() {
  local r id lvl msg first=1
  if [ "$JSON" -eq 1 ]; then
    printf '{"command":"doctor","ok":%s,"exit_code":%s,"result":%s,"checks":[' "$([ $DOCTOR_WORST -lt 2 ] && echo true || echo false)" "$DOCTOR_WORST" \
      "$(jstr "$(case $DOCTOR_WORST in 0) echo PASS;; 1) echo WARN;; *) echo FAIL;; esac)")"
    for r in "${DOCTOR_RESULTS[@]}"; do
      id=${r%%|*}; lvl=${r#*|}; msg=${lvl#*|}; lvl=${lvl%%|*}
      [ $first -eq 1 ] || printf ','
      first=0
      printf '{"id":%s,"level":%s,"message":%s}' "$(jstr "$id")" "$(jstr "$lvl")" "$(jstr "$msg")"
    done
    printf '],"fixed":%s}\n' "$(jarr_str "${DOCTOR_FIXED[@]+"${DOCTOR_FIXED[@]}"}")"
  else
    for r in "${DOCTOR_RESULTS[@]}"; do
      id=${r%%|*}; lvl=${r#*|}; msg=${lvl#*|}; lvl=${lvl%%|*}
      printf '%-5s %-18s %s\n' "$lvl" "$id" "$msg"
    done
    for r in "${DOCTOR_FIXED[@]+"${DOCTOR_FIXED[@]}"}"; do printf 'FIXED %s\n' "$r"; done
    printf 'Result: %s\n' "$(case $DOCTOR_WORST in 0) echo PASS;; 1) echo WARN;; *) echo FAIL;; esac)"
  fi
}

cmd_doctor() {
  local fix=0 a
  for a in "$@"; do
    case $a in
      --json) JSON=1 ;;
      --fix-safe) fix=1 ;;
      -h|--help) doctor_help; return 0 ;;
      *) die "$EX_USAGE" "doctor: unknown argument $a" ;;
    esac
  done
  if [ $fix -eq 1 ]; then take_lock; fi
  doctor_run $fix
  doctor_print
  return $DOCTOR_WORST
}
