#!/usr/bin/env bash
# Installs clp-phpctl to /usr/local/sbin and /usr/local/lib/clp-phpctl (run as root).
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 4; }
src=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
install -d -m 755 /usr/local/lib/clp-phpctl /usr/local/sbin
install -m 644 "$src"/lib/*.sh "$src/lib/sury-key.fpr" /usr/local/lib/clp-phpctl/
if [ -f "$src/../VERSION" ]; then install -m 644 "$src/../VERSION" /usr/local/lib/clp-phpctl/VERSION; fi
install -m 755 "$src/clp-phpctl" /usr/local/sbin/clp-phpctl
# uninstallers are copied so they stay available after the source tree (or release tarball) is gone
install -m 755 "$src/uninstall.sh" /usr/local/sbin/clp-phpctl-uninstall
install -m 755 "$src/web/uninstall-web.sh" /usr/local/lib/clp-phpctl/uninstall-web.sh
install -d -m 700 /var/lib/clp-phpctl
install -d -m 755 /etc/logrotate.d
install -m 644 "$src/logrotate/clp-phpctl" /etc/logrotate.d/clp-phpctl
echo "installed: /usr/local/sbin/clp-phpctl (libs in /usr/local/lib/clp-phpctl)"
