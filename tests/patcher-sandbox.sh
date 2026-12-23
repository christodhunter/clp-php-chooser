#!/usr/bin/env bash
# The patcher's `nginx -t` must work inside the patcher unit's sandbox when /run is really read-only there (0.1.1).
# systemd 255 (this container) leaves /run writable when a unit sets ProtectKernelTunables= or ProtectControlGroups=, so
# those two are left out: /run then behaves as it did on the server where 0.1.0 failed. Run in the container as root.
#   patcher-sandbox.sh [unit file]     (default: the source tree's unit; pass an older one to see it fail)
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/patcher-lib.sh"
. "$here/../src/patcher/patcher-lib.sh"
UNIT=${1:-$here/../systemd/clp-phpctl-patcher.service}
N=clp-phpctl-sbtest-$$
S=$(mktemp -d /var/lib/clp-phpctl-sbtest.XXXXXX)   # not below /tmp: the sandbox has its own
cleanup() { rm -rf "$S" /run/$N.pid /var/lib/nginx/$N; }
trap cleanup EXIT

PROPS=()
while IFS= read -r line; do
  case ${line%%=*} in
    ProtectKernelTunables|ProtectControlGroups) ;;
    NoNewPrivileges|Protect*|Private*|ReadWritePaths|Restrict*|LockPersonality|SystemCall*|CapabilityBoundingSet) PROPS+=(-p "$line") ;;
  esac
done <"$UNIT"
box() { systemd-run --wait --pipe --collect -q "${PROPS[@]}" "$@" 2>&1; }

# a config whose pid file does not exist yet and whose temp dir has to be created and chowned
cat >"$S/nginx.conf" <<C
user clp;
pid /run/$N.pid;
error_log stderr;
events {}
http { access_log off; client_body_temp_path /var/lib/nginx/$N; }
C

check "premise: the sandbox is applied (/etc is read-only)" 1 "$(box sh -c 'touch /etc/clp-phpctl-sbtest 2>/dev/null && { rm /etc/clp-phpctl-sbtest; echo 0; } || echo 1')"
rm -f /run/$N.pid
out=$(box nginx -t -c "$S/nginx.conf"); rc=$?
check "nginx -t, new pid file in /run and temp dir in /var/lib/nginx" 0 "$rc"
[ $rc = 0 ] || printf '    %s\n' "$(printf '%s' "$out" | pl_nginx_err)"
rm -rf /run/$N.pid /var/lib/nginx/$N
out=$(box nginx -t -c /home/clp/services/nginx/nginx.conf); rc=$?
check "nginx -t of CloudPanel's own config" 0 "$rc"
[ $rc = 0 ] || printf '    %s\n' "$(printf '%s' "$out" | pl_nginx_err)"

# the log line keeps the reason even when long warnings come first
w='nginx: [warn] the "listen ... http2" directive is deprecated, use the "http2" directive instead in /home/clp/services/nginx/sites-enabled/cloudpanel.conf:3'
out=$(printf '%s\n' "$w" "$w" "$w" 'nginx: [emerg] open() "/run/clp-nginx.pid" failed (30: Read-only file system)' | pl_nginx_err 200)
checkg "log line: [emerg] survives truncation" 'nginx: \[emerg\] open() "/run/clp-nginx.pid" failed*' "$out"
check "log line: no [warn] left" 0 "$(printf '%s' "$out" | grep -c '\[warn\]')"
check "patcher logs nginx output only through pl_nginx_err" 3 "$(grep -c '| pl_nginx_err' "$here/../src/patcher/clp-phpctl-patcher")"
summary
