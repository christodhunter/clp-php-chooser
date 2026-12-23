#!/usr/bin/env bash
# Installs or upgrades clp-phpctl on an existing CloudPanel server from a release tarball.
#
#   sudo bash get-clp-phpctl.sh <tarball path | https URL> <sha256> [--cli-only | --with-web] [--allow-untested]
#
#   <sha256>          required: the 64 hex digits published with the release (.sha256 file)
#   --cli-only        only the clp-phpctl command (default on a new install)
#   --with-web        also the /phpctl/ admin page and the "PHP Sources" panel link
#                     (an upgrade without either option keeps what is installed)
#   --allow-untested  continue on an OS release or CPU architecture that has not been tested
# Uninstall:  sudo clp-phpctl-uninstall   (--web-only removes just the web page)
#
# The install.sh attached to a GitHub release is this script stamped with that release (scripts/build-release.sh):
# run without <tarball> and <sha256> it downloads that release and checks it against the stamped sha256.
#   curl -fsSL https://github.com/christodhunter/clp-php-chooser/releases/latest/download/install.sh | sudo bash
#   ... | sudo bash -s -- --with-web
set -euo pipefail
umask 022

# stamped by scripts/build-release.sh in dist/install.sh; empty in the repository and in the tarball
RELEASE_VERSION=""
RELEASE_URL=""
RELEASE_SHA256=""

die() { echo "ERROR: $*" >&2; exit "${2:-1}"; }
# a here-document, not read from the script file: there is no file when the script is piped into bash
usage() {
  cat <<'USAGE'
usage: sudo bash get-clp-phpctl.sh <tarball path | https URL> <sha256> [--cli-only | --with-web] [--allow-untested]
       sudo bash install.sh [options]      (a release's install.sh: downloads and verifies that release)
       curl -fsSL <install.sh URL> | sudo bash -s -- [options]

  --cli-only        only the clp-phpctl command (default on a new install)
  --with-web        also the /phpctl/ admin page and the "PHP Sources" panel link
                    (an upgrade without either option keeps what is installed)
  --allow-untested  continue on an OS release or CPU architecture that has not been tested
Uninstall:  sudo clp-phpctl-uninstall   (--web-only removes just the web page)
USAGE
}

main() {
  local src="" want="" mode="" untested=0 a
  for a in "$@"; do
    case $a in
      --cli-only) [ -z "$mode" ] || die "choose one of --cli-only / --with-web" 3; mode=cli ;;
      --with-web) [ -z "$mode" ] || die "choose one of --cli-only / --with-web" 3; mode=web ;;
      --allow-untested) untested=1 ;;
      -h|--help) usage; exit 0 ;;
      -*) die "unknown option $a" 3 ;;
      *) if [ -z "$src" ]; then src=$a; elif [ -z "$want" ]; then want=$a; else die "too many arguments" 3; fi ;;
    esac
  done
  if [ -z "$src" ]; then
    [ -n "$RELEASE_URL" ] && [ -n "$RELEASE_SHA256" ] || {
      usage >&2
      die "this copy is not stamped with a release: pass a tarball (path or https URL) and its sha256, or use the install.sh of a release" 3
    }
    src=$RELEASE_URL want=$RELEASE_SHA256
    echo "Release $RELEASE_VERSION: $RELEASE_URL"
  fi
  if [ -z "$want" ]; then usage >&2; die "a tarball (path or https URL) and its sha256 are both required" 3; fi
  want=$(printf '%s' "$want" | tr 'A-F' 'a-f')
  [[ $want =~ ^[0-9a-f]{64}$ ]] || die "the sha256 must be 64 hex digits" 3
  case $src in
    https://*) ;;
    *://*) die "only https URLs are accepted" 3 ;;
    *) [ -f "$src" ] || die "no such file: $src" 3 ;;
  esac

  # ---- preflight (nothing is changed before all of it passes) ----
  [ "$(id -u)" -eq 0 ] || die "run as root" 4
  command -v dpkg-query >/dev/null || die "unsupported system: Debian or Ubuntu with CloudPanel is required" 2
  [ "$(dpkg-query -W -f='${db:Status-Status}' cloudpanel 2>/dev/null || true)" = installed ] &&
    command -v clpctl >/dev/null && [ -f /home/clp/services/nginx/sites-enabled/cloudpanel.conf ] ||
    die "CloudPanel was not found on this server" 2
  local os rel arch
  os=$(. /etc/os-release && echo "${ID:-unknown}"); rel=$(. /etc/os-release && echo "${VERSION_ID:-unknown}")
  arch=$(dpkg --print-architecture)
  case $os in ubuntu|debian) ;; *) die "unsupported OS '$os'" 2 ;; esac
  case $arch in amd64|arm64) ;; *) die "unsupported CPU architecture '$arch'" 2 ;; esac
  if [ "$os $rel $arch" != "ubuntu 24.04 arm64" ]; then
    echo "WARNING: $os $rel $arch is untested. Only Ubuntu 24.04 on arm64 has been tested." >&2
    [ $untested = 1 ] || die "re-run with --allow-untested to install anyway" 2
  fi
  local c
  for c in tar sha256sum flock install mktemp; do command -v "$c" >/dev/null || die "$c is required" 2; done
  local web_installed=0
  { [ -d /opt/clp-php-chooser ] || [ -e /usr/local/sbin/clp-phpctl-patcher ]; } && web_installed=1
  if [ -z "$mode" ]; then mode=cli; [ $web_installed = 0 ] || mode=web; fi
  [ "$mode $web_installed" != "cli 1" ] ||
    die "the web add-on is installed; upgrade with --with-web, or remove it first (clp-phpctl-uninstall --web-only)" 2
  local f
  for f in /var/lib/clp-phpctl/*/pending.json; do
    [ -e "$f" ] && die "an interrupted switch is pending ($f); run 'clp-phpctl recover' first" 2
  done
  for f in /var/lib/clp-phpctl/jobs/*.json; do
    [ -e "$f" ] && grep -q '"status": "running"' "$f" && die "a switch job is still running ($f); try again later" 5
  done
  if [ -e /run/clp-phpctl-locks/clp-phpctl.lock ]; then
    flock -n /run/clp-phpctl-locks/clp-phpctl.lock true || die "another clp-phpctl command is running" 5
  fi

  # ---- fetch, verify, extract in a root-only directory ----
  work=$(mktemp -d /var/tmp/clp-phpctl-install.XXXXXX)     # 0700
  trap 'rm -rf "$work"' EXIT
  local tb=$work/release.tar.gz
  case $src in
    https://*)
      command -v curl >/dev/null || die "curl is required to download" 2
      curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --max-time 300 --max-filesize 20000000 -o "$tb" "$src" ||
        die "download failed" ;;
    *) cp -- "$src" "$tb" ;;
  esac
  local got; got=$(sha256sum "$tb" | awk '{print $1}')
  [ "$got" = "$want" ] || die "checksum mismatch: expected $want, got $got. Nothing was installed."
  # only plain files and directories below one clp-phpctl-<version>/ top directory
  tar -tzf "$tb" >"$work/names" || die "not a readable tar.gz"
  if grep -qvE '^clp-phpctl-[0-9A-Za-z.+-]+(/|$)' "$work/names" || grep -qE '(^|/)\.\.(/|$)' "$work/names"; then
    die "unexpected paths in the tarball"
  fi
  tar -tvzf "$tb" >"$work/list" || die "not a readable tar.gz"
  if grep -qv '^[-d]' "$work/list"; then die "the tarball contains links or special files"; fi
  mkdir "$work/x"
  tar -xzf "$tb" -C "$work/x" --no-same-owner --no-same-permissions
  local root; root=$(find "$work/x" -mindepth 1 -maxdepth 1 -type d)
  [ -f "$root/VERSION" ] && [ -f "$root/src/install.sh" ] || die "this is not a clp-phpctl release tarball"

  local ver old="" verb=Installing
  ver=$(head -1 "$root/VERSION")
  if [ -x /usr/local/sbin/clp-phpctl ]; then old=$(/usr/local/sbin/clp-phpctl --version | awk '{print $2}'); verb="Upgrading $old ->"; fi
  echo "$verb clp-phpctl $ver ($([ $mode = web ] && echo 'CLI and web add-on' || echo 'CLI only'))"
  if [ $mode = web ]; then
    bash "$root/src/web/install-web.sh" || die "web add-on install failed (see above); the CLI is installed"
  else
    bash "$root/src/install.sh"
  fi
  echo "Done: $(/usr/local/sbin/clp-phpctl --version)"
  echo "Check with: sudo clp-phpctl doctor"
  echo "Uninstall with: sudo clp-phpctl-uninstall   (--web-only removes just the web page)"
}

# Keep this the last line. A download cut off anywhere before the closing brace is a syntax error or runs nothing;
# stdin is closed to main so that nothing it starts can read the rest of a piped script.
{ main "$@" </dev/null; exit; }
