#!/usr/bin/env bash
# Removes clp-phpctl completely: the web add-on (if installed) and then the CLI. Installed as clp-phpctl-uninstall.
# Keeps /var/lib/clp-phpctl (saved states), /etc/clp-phpctl/clp-phpctl.conf and the logs.
#   --web-only     remove only the web page, helper and watcher; keep the CLI
#   --keep-pins    proceed although a PHP version is still pinned to Sury/distro
set -euo pipefail
usage() { sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; }
web_only=0 keep_pins=0
for a in "$@"; do
  case $a in
    --web-only) web_only=1 ;;
    --keep-pins) keep_pins=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 3 ;;
  esac
done
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 4; }
lib=/usr/local/lib/clp-phpctl
die() { echo "ERROR: $*" >&2; exit 2; }

for f in /var/lib/clp-phpctl/*/pending.json; do
  [ -e "$f" ] && die "an interrupted switch is pending ($f); run 'clp-phpctl recover' first"
done
if [ $web_only = 0 ] && [ $keep_pins = 0 ]; then
  for f in /etc/apt/preferences.d/10-clp-phpctl-*.pref; do
    [ -e "$f" ] && die "a PHP version is still switched away from CloudPanel ($f). Switch it back (clp-phpctl switch <ver> cloudpanel) or pass --keep-pins"
  done
fi

if [ -d /opt/clp-php-chooser ] || [ -e /usr/local/sbin/clp-phpctl-patcher ]; then
  # installed copy first; from a source tree or tarball (or an older install without the copy) the sibling script
  uw=$lib/uninstall-web.sh
  [ -f "$uw" ] || uw=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/web/uninstall-web.sh
  [ -f "$uw" ] || die "uninstall-web.sh is missing; run src/web/uninstall-web.sh from a release tarball"
  bash "$uw"
elif [ $web_only = 1 ]; then
  echo "the web add-on is not installed"
fi
[ $web_only = 0 ] || exit 0

rm -rf "$lib" /run/clp-phpctl-locks
rm -f /usr/local/sbin/clp-phpctl /usr/local/sbin/clp-phpctl-uninstall /etc/logrotate.d/clp-phpctl
echo "uninstalled clp-phpctl. Kept: /var/lib/clp-phpctl, /etc/clp-phpctl (if any), /var/log/clp-phpctl*.log"
