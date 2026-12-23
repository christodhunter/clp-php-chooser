# status.sh - `clp-phpctl status`
# shellcheck shell=bash

status_help() {
  cat <<'H'
Usage: clp-phpctl status [--json]

Shows, for every /etc/php/<ver>: package source (cloudpanel|sury|distro|mixed|unknown),
build version, php-fpm unit state, pool listeners (with a TCP connect check), the sites
using the version, clp-phpctl pin, pending/held-back upgrades, extension count and
whether the version is critical for the CloudPanel panel itself (8.1, 8.4, and any version
the panel's own clp-php-fpm unit runs), and why (--json: critical_reason).
Read-only. Exit code 0.
H
}

cmd_status() {
  local a
  for a in "$@"; do
    case $a in
      --json) JSON=1 ;;
      -h|--help) status_help; return 0 ;;
      *) die "$EX_USAGE" "status: unknown argument $a" ;;
    esac
  done
  local ver upg ents=() human=""
  upg=$(upgrade_sim_file)
  policy_prefetch $(php_versions)
  # fill the cache here: unavailable_sources runs in a subshell, which would throw it away for every version
  distro_versions >/dev/null
  for ver in $(php_versions); do
    local inst=0 src build fstate ports="" sites="" site_json="" pin pinsrc="" pend kept ext crit=0 why="" cur
    if [ -n "$(installed_pkgs "$ver")" ]; then inst=1; fi
    src=$(installed_source "$ver")
    build=$(fpm_pkg_version "$ver"); [ -n "$build" ] || build=$(dpkg-query -W -f '${Version}' "php$ver-cli" 2>/dev/null || true)
    fstate=$(systemctl is-active "php$ver-fpm" 2>/dev/null || true); [ -n "$fstate" ] || fstate=unknown
    local dom lsn file ok
    while IFS=$'\t' read -r dom lsn file; do
      [ -n "$dom" ] || continue
      if listen_ok "$lsn"; then ok=1; else ok=0; fi
      site_json+="${site_json:+,}{\"domain\":$(jstr "$dom"),\"listen\":$(jstr "$lsn"),\"answering\":$(jbool $ok)}"
      sites+="${sites:+, }$dom"
      ports+="${ports:+, }$lsn$([ $ok -eq 1 ] || printf '(DOWN)')"
    done < <(pools "$ver")
    pin=0
    if [ -f "$(pin_file "$ver")" ]; then
      pin=1; pinsrc=$(sed -n 's/^Pin: origin *//p' "$(pin_file "$ver")" | head -n1)
    fi
    pend=$(grep -Ec "^Inst php$ver(-| |$)" "$upg" || true)
    kept=$(awk -v re="php$ver(-|\$)" '/have been kept back/ {k=1; next} k && /^  / { for (i=1;i<=NF;i++) if ($i ~ "^" re) c++; next } k { k=0 } END { print c+0 }' "$upg")
    ext=$(php_modules "$ver" | grep -c . || true)
    if is_critical "$ver"; then crit=1; why=$(critical_reason "$ver"); fi
    cur=$(jget "$STATE_DIR/$ver/current.json" source)
    local nst skb unav
    nst=$(state_count "$ver"); skb=$(state_usage_kb "$ver"); skb=${skb:-0}
    unav=$(unavailable_sources "$ver")
    ents+=("{\"version\":$(jstr "$ver"),\"installed\":$(jbool $inst),\"source\":$(jstr "$src"),\"build\":$(jstr "$build"),\"fpm\":$(jstr "$fstate"),\"pools\":[${site_json}],\"pin\":$(jbool $pin),\"pin_origin\":$(jstr "$pinsrc"),\"upgrades_pending\":$(jnum "$pend"),\"held_back\":$(jbool $([ "${kept:-0}" -gt 0 ] && echo 1 || echo 0)),\"extensions\":$(jnum "$ext"),\"panel_critical\":$(jbool $crit),\"critical_reason\":$(jstr "$why"),\"managed_source\":$(jstr "$cur"),\"saved_states\":$(jnum "$nst"),\"state_kb\":$(jnum "$skb"),\"unavailable\":$unav}")
    human+=$(printf '%-5s %-10s %-26s fpm:%-8s ext:%-3s pin:%-3s %s%s\n        sites: %s | listen: %s | saved states: %s (%s MB)' \
      "$ver" "$src" "$build" "$fstate" "$ext" "$([ $pin -eq 1 ] && echo yes || echo no)" \
      "$([ "${pend:-0}" -gt 0 ] && echo "upgrades:$pend ")" "$([ $crit -eq 1 ] && echo '[PANEL-CRITICAL]')" \
      "${sites:--}" "${ports:--}" "${nst:-0}" "$(( ${skb:-0} / 1024 ))")$'\n'
    [ -z "$why" ] || human+="        panel-critical: $why"$'\n'
  done
  rm -f "$upg"; UPGRADE_SIM=""
  if [ "$JSON" -eq 1 ]; then
    local IFS=,
    printf '{"command":"status","ok":true,"exit_code":0,"state_total_kb":%s,"state_warn_mb":%s,"versions":[%s]}\n' "$(jnum "$(state_usage_kb)")" "$(conf_warn_mb)" "${ents[*]}"
  else
    printf '%s' "$human"
    printf 'saved states total: %s MB in %s (warn above %s MB; clp-phpctl prune)\n' "$(( $(state_usage_kb) / 1024 ))" "$STATE_DIR" "$(conf_warn_mb)"
  fi
  return 0
}
