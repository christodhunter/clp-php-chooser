#!/usr/bin/env bash
# Removes the web add-on (not the clp-phpctl CLI). Removes the nginx block and menu link through
# clp-phpctl-patcher remove (surgical, checks against the saved pristine sha256), then the watcher, units and files.
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 4; }
NGX_CONF=/home/clp/services/nginx/nginx.conf
VHOST=/home/clp/services/nginx/sites-enabled/cloudpanel.conf
BK=/var/lib/clp-phpctl/nginx-backup
PANEL_URL=https://127.0.0.1:8443
say() { printf '==> %s\n' "$*"; }
code() { curl -sk -o /dev/null -m 10 -w '%{http_code}' "$1" || true; }

for f in /var/lib/clp-phpctl/jobs/*.json; do
  [ -e "$f" ] && grep -q '"status": "running"' "$f" && { echo "a job is still running ($f); refusing" >&2; exit 1; }
done 2>/dev/null || true

say "disarming the watcher and removing the patched blocks (nginx block, menu link)"
systemctl disable --now clp-phpctl-patcher.path clp-phpctl-patcher.timer >/dev/null 2>&1 || true   # never stop a running service mid-apply: remove waits for its lock
if [ -x /usr/local/sbin/clp-phpctl-patcher ]; then
  /usr/local/sbin/clp-phpctl-patcher remove --wait 60 || { echo "patcher remove failed or is deferred; add-on files left in place. Retry later." >&2; \
    systemctl enable --now clp-phpctl-patcher.path clp-phpctl-patcher.timer >/dev/null 2>&1 || true; exit 1; }
elif [ -f "$VHOST" ] && grep -q '# BEGIN clp-php-chooser' "$VHOST"; then
  echo "patcher missing but the nginx block is present in $VHOST; remove it by hand (between the BEGIN/END markers)" >&2; exit 1
fi
rm -f /etc/apt/apt.conf.d/99clp-phpctl /etc/systemd/system/clp-phpctl-patcher.service /etc/systemd/system/clp-phpctl-patcher.path /etc/systemd/system/clp-phpctl-patcher.timer /usr/local/sbin/clp-phpctl-patcher
say "stopping and removing units, files, user"
systemctl disable --now clp-phpctl-web.socket clp-phpctl-web.service clp-phpctl-helper.socket >/dev/null 2>&1 || true
systemctl stop 'clp-phpctl-helper@*' >/dev/null 2>&1 || true
rm -f /etc/systemd/system/clp-phpctl-helper.socket /etc/systemd/system/clp-phpctl-helper@.service \
      /etc/systemd/system/clp-phpctl-web.socket /etc/systemd/system/clp-phpctl-web.service
systemctl reset-failed "clp-phpctl-patcher*" >/dev/null 2>&1 || true
systemctl daemon-reload
rm -rf /opt/clp-php-chooser /run/clp-phpctl /var/lib/clp-phpctl/jobs "$BK" /var/lib/clp-phpctl/pristine /var/lib/clp-phpctl/patch-state.json /var/lib/clp-phpctl/pending /var/lib/clp-phpctl/work.*
# /etc/clp-phpctl: the web add-on's files go; clp-phpctl.conf is CLI configuration and stays, as does the test-mode marker
# of a running test (it belongs to the test runner, not to the add-on)
find /etc/clp-phpctl -mindepth 1 ! -name test-mode ! -name clp-phpctl.conf -delete 2>/dev/null || true
rmdir /etc/clp-phpctl 2>/dev/null || true
id clp-phpctl >/dev/null 2>&1 && userdel clp-phpctl || true
getent group clp-phpctl >/dev/null && groupdel clp-phpctl || true
say "uninstalled. panel /login=$(code "$PANEL_URL/login")."
cat <<'N'
Kept on purpose (not part of the add-on's files; remove by hand if you want them gone):
  - the CLI /usr/local/sbin/clp-phpctl and /usr/local/lib/clp-phpctl, /etc/logrotate.d/clp-phpctl
    (remove them with clp-phpctl-uninstall), and /etc/clp-phpctl/clp-phpctl.conf if you created one
  - /var/lib/clp-phpctl (saved pre-switch states, current.json, cloudpanel-pref.sha256) and the logs /var/log/clp-phpctl*.log
  - the audit log /var/log/clp-phpctl-helper.log
  - the Sury source and key if a switch used them: /etc/apt/sources.list.d/php-sury.list, /etc/apt/keyrings/clp-phpctl-sury.gpg
  - any pin /etc/apt/preferences.d/10-clp-phpctl-<ver>.pref: a PHP version switched to Sury/distro stays pinned to that origin.
    Switch it back first (clp-phpctl switch <ver> cloudpanel) or delete the pin file, otherwise apt keeps taking that version from there.
N
