#!/usr/bin/env bash
# Installs the clp-phpctl web add-on: root helper, unprivileged web service, admin auth check, and (through
# clp-phpctl-patcher) the nginx block + menu link, kept alive by a watcher. Idempotent; the patcher rolls its
# changes back byte for byte when nginx -t, Twig lint, reload or the panel health check fails.
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 4; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/.." && pwd)            # src/
repo=$(cd "$root/.." && pwd)
VHOST=/home/clp/services/nginx/sites-enabled/cloudpanel.conf
BK=/var/lib/clp-phpctl/nginx-backup
PANEL_URL=https://127.0.0.1:8443
OPT=/opt/clp-php-chooser
# test-only override of the nginx block: honoured only while the root-owned marker /etc/clp-phpctl/test-mode exists (L8)
test_mode() {
  local f=/etc/clp-phpctl/test-mode own mode pid
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  { read -r own mode; } < <(stat -c '%u %a' "$f" 2>/dev/null) || return 1
  [ "$own" = 0 ] || return 1
  [[ $mode =~ ^[0-7]+$ ]] && (( (8#$mode & 8#022) == 0 )) || return 1
  pid=$(head -c 16 "$f" 2>/dev/null | tr -dc '0-9')
  [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null
}
BLOCK_FILE=$root/nginx/phpctl.block.conf
if [ -n "${CLP_PHPCTL_BLOCK_FILE:-}" ] && test_mode; then BLOCK_FILE=$CLP_PHPCTL_BLOCK_FILE; fi

say() { printf '==> %s\n' "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
code() { curl -sk -o /dev/null -m 10 -w '%{http_code}' "$1" || true; }

command -v python3 >/dev/null || fail "python3 is required"
command -v nginx >/dev/null || fail "nginx not found"
[ -f "$VHOST" ] || fail "$VHOST not found (is this a CloudPanel server?)"
say "installing/refreshing the clp-phpctl CLI"; bash "$root/install.sh" >/dev/null

say "user, group, directories"
getent group clp-phpctl >/dev/null || groupadd --system clp-phpctl
id clp-phpctl >/dev/null 2>&1 || useradd --system --gid clp-phpctl --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin clp-phpctl
install -d -m 755 -o root -g root "$OPT" "$OPT/helper" "$OPT/web" "$OPT/web/static" "$OPT/auth"
install -d -m 750 -o root -g clp-phpctl /etc/clp-phpctl
install -d -m 700 /var/lib/clp-phpctl /var/lib/clp-phpctl/jobs
if [ ! -s /etc/clp-phpctl/web.secret ]; then
  say "generating the CSRF secret"
  ( umask 077; head -c 48 /dev/urandom | base64 -w0 > /etc/clp-phpctl/web.secret )
fi
chown root:clp-phpctl /etc/clp-phpctl/web.secret; chmod 640 /etc/clp-phpctl/web.secret

say "files"
install -m 755 "$root/helper/clp-phpctl-helper.py" "$OPT/helper/"
install -m 755 "$root/web/clp-phpctl-web.py" "$OPT/web/"
install -m 644 "$root"/web/static/* "$OPT/web/static/"
install -m 644 "$root/auth/auth.php" "$OPT/auth/auth.php"
for u in clp-phpctl-helper.socket clp-phpctl-helper@.service clp-phpctl-web.socket clp-phpctl-web.service; do
  install -m 644 "$repo/systemd/$u" /etc/systemd/system/
done
touch /var/log/clp-phpctl-helper.log; chmod 600 /var/log/clp-phpctl-helper.log
systemctl daemon-reload
systemctl enable clp-phpctl-helper.socket clp-phpctl-web.socket >/dev/null 2>&1
systemctl reset-failed clp-phpctl-web.service clp-phpctl-web.socket clp-phpctl-helper.socket >/dev/null 2>&1 || true   # quick re-installs must not hit the start limit
systemctl restart clp-phpctl-helper.socket clp-phpctl-web.socket
systemctl is-active --quiet clp-phpctl-web.service && systemctl restart clp-phpctl-web.service || true

say "patcher (nginx block, PHP Sources menu link), watcher units, apt hook"
PAT=$OPT/patcher
install -d -m 755 -o root -g root "$PAT"
install -m 755 "$root/patcher/clp-phpctl-patcher" "$PAT/"
install -m 644 "$root/patcher/patcher-lib.sh" "$root/patcher/twig.block" "$PAT/"
install -m 644 "$BLOCK_FILE" "$PAT/nginx.block"
ln -sfn "$PAT/clp-phpctl-patcher" /usr/local/sbin/clp-phpctl-patcher
install -m 644 "$root/patcher/99clp-phpctl" /etc/apt/apt.conf.d/99clp-phpctl
for u in clp-phpctl-patcher.service clp-phpctl-patcher.path clp-phpctl-patcher.timer; do install -m 644 "$repo/systemd/$u" /etc/systemd/system/; done
systemctl daemon-reload
rm -rf "$BK"      # old pre-patcher backup location (the patcher keeps pristine copies per CloudPanel version)
# apply first (rolls everything back itself on any failure), only then arm the watcher
/usr/local/sbin/clp-phpctl-patcher apply --wait 60 || fail "patcher did not apply (see /var/log/clp-phpctl-patcher.log); panel files were left or restored unchanged"
[ "$(/usr/local/sbin/clp-phpctl-patcher status --json | sed -n 's/.*"live":"\([a-z]*\)".*/\1/p')" = applied ] || fail "patcher is deferred or paused: $(/usr/local/sbin/clp-phpctl-patcher status | head -1)"
systemctl enable --now clp-phpctl-patcher.path clp-phpctl-patcher.timer >/dev/null 2>&1
after=$(code "$PANEL_URL/login")
pc=$(code "$PANEL_URL/phpctl/")
[ "$after" = 200 ] && [ "$pc" = 302 ] || fail "panel /login=$after /phpctl/=$pc after patching"
say "installed. panel /login=$after, /phpctl/ unauthenticated=$pc, patcher: $(/usr/local/sbin/clp-phpctl-patcher check)"
