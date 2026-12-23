# apt.sh - policy queries, Sury setup, pins and the swap plan.
# shellcheck shell=bash

# PIN_DIR is only set while planning in the isolated apt environment (plan_env_init)
pin_file() { printf '%s/10-clp-phpctl-%s.pref' "${PIN_DIR:-$PREF_DIR}" "$1"; }

# ---- batched policy (status only) -------------------------------------------
# Every apt-cache call loads the whole package cache (about 0.5 s when apt keeps no pkgcache.bin), so `status`
# fetches the policy of all php packages it needs in ONE call and answers the later queries from that text.
# In memory, for the current process only: nothing is stored between runs, so there is no stale data after a switch.
# Unset (switch, rollback, plan, doctor) or a name outside the batch: apt_policy asks apt-cache directly.
POLICY_RAW=""; POLICY_NAMES=""; FPM_PKGNAMES=""; FPM_PKGNAMES_DONE=0

# fpm_pkgnames : every phpX.Y-fpm package apt knows about, version order
fpm_pkgnames() {
  if [ "$FPM_PKGNAMES_DONE" -eq 1 ]; then printf '%s' "$FPM_PKGNAMES"; return 0; fi
  apt-cache pkgnames php 2>/dev/null | grep -E '^php[0-9]+\.[0-9]+-fpm$' | sort -V || true
}

# policy_prefetch VER... : one apt-cache policy call for all phpX.Y-fpm, each VER's fpm and all installed php<ver>* packages
policy_prefetch() {
  local v names
  # test hook: the unbatched reference path, for the output equivalence test
  if test_flag CLP_PHPCTL_TEST_NO_PREFETCH; then return 0; fi
  FPM_PKGNAMES=$(fpm_pkgnames); FPM_PKGNAMES_DONE=1
  names=$( { printf '%s\n' $FPM_PKGNAMES
             for v in "$@"; do printf 'php%s-fpm\n' "$v"; done
             dpkg-query -W -f '${db:Status-Abbrev}\t${Package}\n' 'php*' 2>/dev/null | awk -F'\t' '$1 ~ /^ii/ && $2 ~ /^php[0-9]/ { print $2 }'
           } | awk 'NF && !seen[$0]++')
  [ -n "$names" ] || return 0
  POLICY_RAW=$(apt-cache policy $names 2>/dev/null || true)
  if [ -n "$POLICY_RAW" ]; then POLICY_NAMES=" ${names//$'\n'/ } "; fi
}

# apt_policy PKG... : same text as `apt-cache policy PKG...`
apt_policy() {
  local p
  if [ -n "$POLICY_NAMES" ]; then
    for p in "$@"; do
      case $POLICY_NAMES in *" $p "*) ;; *) apt-cache policy "$@" 2>/dev/null; return ;; esac
    done
    printf '%s\n' "$POLICY_RAW" | awk -v want="$*" '
      BEGIN { n = split(want, a, " "); for (i = 1; i <= n; i++) w[a[i]] = 1 }
      /^[^ ]/ { p = $1; sub(/:$/, "", p); on = (p in w) }
      on'
  else
    apt-cache policy "$@" 2>/dev/null
  fi
}

# policy_tsv PKG... -> see policy_parse
policy_tsv() { apt_policy "$@" | policy_parse; }

# pkg_source PKG VERSION HOSTS -> detect_source
installed_source() { # VER -> cloudpanel|sury|distro|mixed|unknown|none
  local ver=$1 names=() n v rows src srcs="" line
  while IFS=$'\t' read -r n v; do
    case $n in "php$ver"|"php$ver-"*) names+=("$n") ;; esac
  done < <(installed_pkgs "$ver")
  [ ${#names[@]} -gt 0 ] || { echo none; return; }
  rows=$(policy_tsv "${names[@]}")
  while IFS=$'\t' read -r n inst cand chosts ihosts; do
    [ -n "$n" ] || continue
    src=$(detect_source "$inst" "$ihosts")
    case " $srcs " in *" $src "*) ;; *) srcs+=" $src" ;; esac
  done <<<"$rows"
  srcs=${srcs# }
  # a mix of a known source and "unknown" counts as that known source
  line=$(printf '%s\n' $srcs | grep -v '^unknown$' || true)
  case $(printf '%s\n' "$line" | grep -c .) in
    0) echo unknown ;;
    1) echo "$line" ;;
    *) echo mixed ;;
  esac
}

# ---- Sury ------------------------------------------------------------------
# Trust model: the Sury archive key is downloaded over https only, its primary-key FINGERPRINT must equal the
# value pinned in lib/sury-key.fpr (or the one given with --accept-sury-key=), and it is installed as a
# dedicated keyring used only through signed-by= (never into trusted.gpg.d, never via the keyring .deb).
SURY_KEY_URL_DEFAULT="https://packages.sury.org/php/apt.gpg"
SURY_ACCEPT_FPR=""
SURY_ERR=""
SURY_CREATED=0
SURY_LIST_OUT=""   # where setup_sury writes; set to a temp path while planning
SURY_KEY_OUT=""

sury_configured() { [ -f "$SURY_LIST" ] && [ -f "$SURY_KEY_LIVE" ]; }

sury_pinned_fpr() {
  local f; f=$(test_env CLP_PHPCTL_SURY_FPR_FILE "${LIBDIR:-/usr/local/lib/clp-phpctl}/sury-key.fpr")
  [ -r "$f" ] || return 1
  grep -Ev '^[[:space:]]*(#|$)' "$f" | head -n1 | tr -d ' \r' | tr 'a-f' 'A-F'
}

# key_fingerprints FILE -> primary-key fingerprints, one per line (uses a throw-away GNUPGHOME)
key_fingerprints() {
  local gh out
  gh=$(mktemp -d /tmp/clp-phpctl-gnupg.XXXXXX) || return 1
  out=$(GNUPGHOME=$gh gpg --batch --quiet --show-keys --with-colons "$1" 2>/dev/null | awk -F: '$1=="pub"{p=1;next} $1=="fpr"&&p{print $10;p=0}')
  rm -rf "$gh"
  printf '%s\n' "$out" | grep -E '^[0-9A-F]{40}$' || true
}

# sury_key_ok FILE -> 0 when the file holds exactly one certificate and its fingerprint is the expected one
sury_key_ok() {
  local want fprs n
  if [ -n "$SURY_ACCEPT_FPR" ]; then want=$SURY_ACCEPT_FPR; else want=$(sury_pinned_fpr) || { SURY_ERR="no pinned Sury key fingerprint (lib/sury-key.fpr missing)"; return 1; }; fi
  [ -n "$want" ] || { SURY_ERR="no pinned Sury key fingerprint"; return 1; }
  fprs=$(key_fingerprints "$1")
  n=$(printf '%s\n' "$fprs" | grep -c . || true)
  if [ "$n" -ne 1 ]; then SURY_ERR="the Sury key file holds $n certificates (expected exactly 1)"; return 1; fi
  if [ "$fprs" != "$want" ]; then
    SURY_ERR="Sury key fingerprint MISMATCH: got $fprs, expected $want. Nothing was changed. If Sury rotated its key, verify the new fingerprint yourself and re-run with --accept-sury-key=<fingerprint>"
    return 1
  fi
}

# sury_fetch_key OUTFILE : download (https only), verify the fingerprint, write OUTFILE (0644 root)
sury_fetch_key() {
  local out=$1 url t; url=$(test_env CLP_PHPCTL_TEST_SURY_KEY_URL "$SURY_KEY_URL_DEFAULT")
  t=$(mktemp -d /tmp/clp-phpctl-key.XXXXXX) || { SURY_ERR="mktemp failed"; return 1; }
  if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --silent --show-error --max-time 30 -o "$t/key.raw" "$url" 2>"$t/curl.err"; then
    SURY_ERR="could not download the Sury key from $url: $(tr '\n' ' ' <"$t/curl.err" | cut -c1-200)"; rm -rf "$t"; return 1
  fi
  if head -c 64 "$t/key.raw" | grep -q 'BEGIN PGP'; then
    if ! GNUPGHOME=$t gpg --batch --quiet --dearmor <"$t/key.raw" >"$t/key.gpg" 2>/dev/null; then SURY_ERR="could not dearmor the Sury key"; rm -rf "$t"; return 1; fi
  else
    cp "$t/key.raw" "$t/key.gpg"
  fi
  if ! sury_key_ok "$t/key.gpg"; then rm -rf "$t"; return 1; fi
  install -d -m 755 -o root -g root "$(dirname "$out")" && install -m 644 -o root -g root "$t/key.gpg" "$out" || { SURY_ERR="cannot install $out"; rm -rf "$t"; return 1; }
  rm -rf "$t"
}

# setup_sury : verified key + signed-by source list. SURY_CREATED=1 when the list was created or replaced.
# Writes to SURY_KEY_OUT / SURY_LIST_OUT (defaults: the live paths).
setup_sury() {
  local codename arch key=${SURY_KEY_OUT:-$SURY_KEY_LIVE} list=${SURY_LIST_OUT:-$SURY_LIST} want
  codename=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}")
  [ -n "$codename" ] || { SURY_ERR="cannot determine distribution codename"; return 1; }
  arch=$(dpkg --print-architecture)
  if [ ! -f "$key" ] || ! sury_key_ok "$key"; then
    say "    fetching and verifying the Sury archive key"
    sury_fetch_key "$key" || return 1
  fi
  want=$(printf 'deb [arch=%s signed-by=%s] https://packages.sury.org/php/ %s main\n' "$arch" "$key" "$codename")
  if [ ! -f "$list" ] || [ "$(cat "$list")" != "$want" ]; then
    [ ! -f "$list" ] || say "    replacing $list (legacy or different source line) with the signed-by version"
    printf '%s\n' "$want" >"$list.new" && chmod 644 "$list.new" && mv -f "$list.new" "$list" || { SURY_ERR="cannot write $list"; return 1; }
    SURY_CREATED=1
  fi
}

apt_update() { timeout --foreground -k 15 300 apt-get "${APT_NET[@]}" update >>"$LOG_FILE" 2>&1; }

# plan_env_init VER TARGET : private apt environment (temp dir 0700) so `--dry-run`/plan never touch the live
# /etc/apt, /var/lib/apt/lists, dpkg state or the keyring. Exports APT_CONFIG; callers see a normal apt.
plan_env_init() {
  local ver=$1 target=$2 T f b
  T=$(mktemp -d /tmp/clp-phpctl-plan.XXXXXX) || return 1
  chmod 700 "$T"; PLAN_TMP=$T
  mkdir -p -m 700 "$T/etc/sources.list.d" "$T/etc/preferences.d" "$T/lists/partial" "$T/cache/archives/partial"
  [ ! -f /etc/apt/sources.list ] || cp -p /etc/apt/sources.list "$T/etc/sources.list"
  [ ! -f /etc/apt/preferences ] || cp -p /etc/apt/preferences "$T/etc/preferences"
  for f in /etc/apt/sources.list.d/*; do
    [ -f "$f" ] || continue
    b=${f##*/}
    [ "$target" = sury ] && [ "$b" = "$(basename "$SURY_LIST")" ] && continue
    cp -p "$f" "$T/etc/sources.list.d/$b"
  done
  for f in /etc/apt/preferences.d/*; do
    [ -f "$f" ] || continue
    b=${f##*/}
    [ "$b" = "10-clp-phpctl-$ver.pref" ] && continue
    cp -p "$f" "$T/etc/preferences.d/$b"
  done
  cp -a /var/lib/apt/lists/. "$T/lists/" 2>/dev/null || true
  rm -f "$T/lists/lock"
  cat >"$T/apt.conf" <<CONF
Dir::Etc::sourcelist "$T/etc/sources.list";
Dir::Etc::sourceparts "$T/etc/sources.list.d";
Dir::Etc::preferences "$T/etc/preferences";
Dir::Etc::preferencesparts "$T/etc/preferences.d";
Dir::State::lists "$T/lists";
Dir::Cache "$T/cache";
CONF
  export APT_CONFIG="$T/apt.conf"
  PIN_DIR="$T/etc/preferences.d"
  SURY_LIST_OUT="$T/etc/sources.list.d/$(basename "$SURY_LIST")"
  SURY_KEY_OUT="$T/sury.gpg"
  # reuse the already verified live key when there is one (offline friendly)
  if [ -f "$SURY_KEY_LIVE" ] && sury_key_ok "$SURY_KEY_LIVE"; then cp -p "$SURY_KEY_LIVE" "$SURY_KEY_OUT"; fi
}

# ---- pins ------------------------------------------------------------------
# write_pin VER SOURCE : (re)write the pin that makes php<ver>* come from SOURCE. cloudpanel = no pin.
write_pin() {
  local ver=$1 src=$2 f hosts h
  f=$(pin_file "$ver")
  case $src in
    cloudpanel) rm -f "$f"; return 0 ;;
    sury) hosts=$SURY_HOST ;;
    distro) hosts=$(distro_hosts "$ver") ;;
  esac
  [ -n "${hosts:-}" ] || { no_repo_message "$ver" "$src"; return 1; }
  : >"$f"
  {
    printf '# managed by clp-phpctl: php%s comes from %s\n' "$ver" "$src"
    for h in $hosts; do
      printf 'Package: php%s*\nPin: origin %s\nPin-Priority: 1001\n\n' "$ver" "$h"
    done
  } >"$f"
}

# distro_hosts VER : distro archive hosts that serve php<ver>-fpm
distro_hosts() {
  # every version's hosts, not just the candidate's: parse the raw table
  apt-cache policy "php$1-fpm" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[a-z]+:\/\// { h=$2; sub(/^[a-z]+:\/\//,"",h); sub(/\/.*/,"",h); print h }' \
    | sort -u | while read -r h; do host_matches_source "$h" distro && printf '%s\n' "$h"; done
}

# all_policy_hosts VER : every host serving any version of php<ver>-fpm (from the raw policy table)
all_policy_hosts() {
  apt_policy "php$1-fpm" | awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[a-z]+:\/\// { h=$2; sub(/^[a-z]+:\/\//,"",h); sub(/\/.*/,"",h); print h }' | sort -u
}

os_label() { ( . /etc/os-release 2>/dev/null; printf '%s %s' "${NAME:-the distribution}" "${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}" ) | sed 's/ *$//'; }

# distro_versions : PHP X.Y versions the distro archive serves (space separated, ascending). One apt-cache call, cached.
DISTRO_VERS_CACHE=""; DISTRO_VERS_DONE=0
distro_versions() {
  if [ $DISTRO_VERS_DONE -eq 0 ]; then
    local pkgs pair p h v out="" seen=" "
    pkgs=$(fpm_pkgnames)
    if [ -n "$pkgs" ]; then
      while read -r p h; do
        v=${p#php}; v=${v%-fpm}
        case $seen in *" $v "*) continue ;; esac
        if host_matches_source "$h" distro; then out+="$v "; seen+="$v "; fi
      done < <(apt_policy $pkgs | awk '/^[^ ]/ { p=$1; sub(/:$/,"",p); next } $1 ~ /^[0-9]+$/ && $2 ~ /^[a-z]+:\/\// { h=$2; sub(/^[a-z]+:\/\//,"",h); sub(/\/.*/,"",h); print p, h }')
    fi
    DISTRO_VERS_CACHE=${out% }; DISTRO_VERS_DONE=1
  fi
  printf '%s' "$DISTRO_VERS_CACHE"
}

# no_repo_message VER SOURCE : why no repository serves php<ver>
no_repo_message() {
  local ver=$1 src=$2 vs
  case $src in
    distro)
      vs=$(distro_versions)
      if [ -n "$vs" ]; then printf '%s ships php %s only; no php%s in distro repos' "$(os_label)" "$(printf '%s' "$vs" | sed 's/ /, php /g')" "$ver"
      else printf '%s ships no versioned phpX.Y packages in its distro repos; no php%s in distro repos' "$(os_label)" "$ver"; fi ;;
    *) printf 'no %s repository found that serves php%s' "$src" "$ver" ;;
  esac
}

# unavailable_sources VER -> JSON object {"distro":"reason",...} for sources that can already be seen as unusable.
# Sury is never listed: its list may not be configured yet, only the plan can tell.
unavailable_sources() {
  local ver=$1 hosts h out="" cph=0 distro=0
  hosts=$(all_policy_hosts "$ver")
  for h in $hosts; do host_matches_source "$h" cloudpanel && cph=1; host_matches_source "$h" distro && distro=1; done
  if [ $distro -eq 0 ]; then out+="${out:+,}\"distro\":$(jstr "$(no_repo_message "$ver" distro)")"; fi
  if [ $cph -eq 0 ]; then out+="${out:+,}\"cloudpanel\":$(jstr "the CloudPanel repository has no php$ver build")"; fi
  printf '{%s}' "$out"
}

# ---- plan ------------------------------------------------------------------
# cloudpanel_baseline_modules VER : modules seen on CloudPanel's own builds (from saved pre-states)
cloudpanel_baseline_modules() {
  local d
  for d in "$STATE_DIR/$1"/*/; do
    [ -f "$d/complete" ] && [ "$(cat "$d/source" 2>/dev/null)" = cloudpanel ] && cat "$d/extensions.txt"
  done 2>/dev/null | sort -u
}

# build_plan VER TARGET OUTDIR ALLOWED_MISSING(csv)
# writes OUTDIR/{install.list,remove.list,missing.list,extmap.txt}; returns 0 ok, 1 missing extensions, 2 other problem
build_plan() {
  local ver=$1 target=$2 out=$3 allowed=$4
  local n v mod suf names=() pkgs=() mods=() rows hosts cand common_cand provides forced
  : >"$out/install.list"; : >"$out/remove.list"; : >"$out/missing.list"; : >"$out/extmap.txt"; : >"$out/dropped.list"
  declare -A INSTALLED=() CANDV=() CANDH=() ADD=()

  while IFS=$'\t' read -r n v; do pkgs+=("$n"); INSTALLED[$n]=$v; done < <(installed_pkgs "$ver")
  [ ${#pkgs[@]} -gt 0 ] || { echo "php$ver is not installed"; return 2; }
  while IFS= read -r mod; do [ -n "$mod" ] && mods+=("$mod"); done < <(php_modules "$ver")

  names=("${pkgs[@]}")
  for mod in "${mods[@]}"; do
    ext_builtin_in "$ver" "$mod" && continue
    suf=$(ext_suffix "$mod")
    names+=("php$ver-$suf")
  done
  names+=("php$ver-common")
  rows=$(policy_tsv $(printf '%s\n' "${names[@]}" | sort -u))
  while IFS=$'\t' read -r n _ cand hosts _; do
    CANDV[$n]=$cand; CANDH[$n]=$hosts
  done <<<"$rows"

  # 1. every installed package needs a candidate from the target
  for n in "${pkgs[@]}"; do
    cand=${CANDV[$n]:-"(none)"}
    if [ "$cand" != "(none)" ] && any_host_matches "${CANDH[$n]:-}" "$target"; then
      printf '%s\n' "$n" >>"$out/install.list"
    else
      printf '%s\n' "$n" >>"$out/remove.list"
      printf 'pkg:%s\t%s\n' "$n" "no $target build" >>"$out/extmap.txt"
    fi
  done

  # 2. every loaded module must be provided by the target
  forced=",$(test_env CLP_PHPCTL_TEST_MISSING_EXT ""),"
  common_cand=${CANDV["php$ver-common"]:-}
  provides=""
  if [ -n "$common_cand" ] && [ "$common_cand" != "(none)" ] && any_host_matches "${CANDH["php$ver-common"]:-}" "$target"; then
    provides=$(apt-cache show "php$ver-common=$common_cand" 2>/dev/null | sed -n 's/^Provides: *//p' | head -n1 | tr ',' '\n' | tr -d ' ')
  fi
  local baseline=""
  if [ "$target" = cloudpanel ]; then baseline=$(cloudpanel_baseline_modules "$ver"); fi
  for mod in "${mods[@]}"; do
    suf=$(ext_suffix "$mod")
    if [[ $forced == *",$mod,"* ]]; then
      printf '%s\n' "$mod" >>"$out/missing.list"; printf '%s\tFORCED-MISSING\n' "$mod" >>"$out/extmap.txt"; continue
    fi
    if ext_builtin "$mod"; then printf '%s\tbuiltin\n' "$mod" >>"$out/extmap.txt"; continue; fi
    if ext_builtin_in "$ver" "$mod"; then printf '%s\tbuiltin (part of the PHP core since %s)\n' "$mod" "$(for e in $BUILTIN_SINCE; do [ "${e%%:*}" = "$mod" ] && echo "${e#*:}"; done)" >>"$out/extmap.txt"; continue; fi
    n="php$ver-$suf"
    cand=${CANDV[$n]:-"(none)"}
    if [ "$cand" != "(none)" ] && any_host_matches "${CANDH[$n]:-}" "$target"; then
      if [ -z "${INSTALLED[$n]:-}" ] && [ -z "${ADD[$n]:-}" ]; then
        ADD[$n]=1; printf '%s\n' "$n" >>"$out/install.list"
      fi
      printf '%s\tpackage %s\n' "$mod" "$n" >>"$out/extmap.txt"; continue
    fi
    if printf '%s\n' "$provides" | grep -qx "php$ver-$suf"; then
      printf '%s\tprovided by php%s-common\n' "$mod" "$ver" >>"$out/extmap.txt"; continue
    fi
    if [ "$target" = cloudpanel ]; then
      case " $CP_BUNDLED " in *" $mod "*) printf '%s\tbundled in CloudPanel php%s packages\n' "$mod" "$ver" >>"$out/extmap.txt"; continue ;; esac
    fi
    if [ "$target" = cloudpanel ] && [ -n "$baseline" ] && ! printf '%s\n' "$baseline" | grep -qx "$mod"; then
      # an extra the Sury/distro packages added (igbinary, msgpack...): CloudPanel never had it
      printf '%s\n' "$mod" >>"$out/dropped.list"
      printf '%s\tdropped (was not present on CloudPanel builds)\n' "$mod" >>"$out/extmap.txt"; continue
    fi
    printf '%s\n' "$mod" >>"$out/missing.list"
    printf '%s\tMISSING\n' "$mod" >>"$out/extmap.txt"
  done

  # allowed-missing: drop from missing list
  if [ -s "$out/missing.list" ]; then
    local left="" m
    while IFS= read -r m; do
      [[ ",$allowed," == *",$m,"* ]] || left+="$m"$'\n'
    done <"$out/missing.list"
    printf '%s' "$left" >"$out/missing.list"
    [ -z "$left" ] || return 1
  fi
  return 0
}

# check_simulation VER SIMFILE REMOVELIST : returns 0 if acceptable, prints reasons otherwise
check_simulation() {
  local ver=$1 sim=$2 rl=$3 act pkg bad=0
  while IFS=$'\t' read -r act pkg; do
    case $act in
      Remv)
        if grep -qx "$pkg" "$rl" 2>/dev/null; then continue; fi
        echo "simulation would remove $pkg"; bad=1 ;;
      Inst|Conf)
        case $pkg in
          php-common|cloudpanel) echo "simulation would change $pkg"; bad=1 ;;
          php"$ver"|php"$ver"-*) ;;
          php[0-9]*) echo "simulation would change other PHP version package $pkg"; bad=1 ;;
        esac ;;
    esac
  done < <(sim_actions <"$sim")
  return $bad
}
