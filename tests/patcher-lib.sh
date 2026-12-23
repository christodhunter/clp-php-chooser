#!/usr/bin/env bash
# Shared helpers for tests/patcher-*.sh (inside the clp-test container, as root). Builds on web-lib.sh.
. "$(dirname "${BASH_SOURCE[0]}")/web-lib.sh"
P=/usr/local/sbin/clp-phpctl-patcher
VHOST=/home/clp/services/nginx/sites-enabled/cloudpanel.conf
APP=/home/clp/htdocs/app/files
TW_F=$APP/templates/Frontend/Partial/header.html.twig
TW_A=$APP/templates/Admin/Partial/header.html.twig
STATEF=/var/lib/clp-phpctl/patch-state.json
FILES=("$VHOST" "$TW_F" "$TW_A")
SNAP=/root/.patchertest/snap; mkdir -p "$SNAP"

sha() { sha256sum "$1" | awk '{print $1}'; }
shas() { local f; for f in "${FILES[@]}"; do sha "$f"; done | tr '\n' ' '; }
snapshot() { local n=$1 i=0 f; mkdir -p "$SNAP/$n"; for f in "${FILES[@]}"; do cp -p "$f" "$SNAP/$n/$i"; i=$((i+1)); done; }
restore_snapshot() { local n=$1 i=0 f; for f in "${FILES[@]}"; do cp -p "$SNAP/$n/$i" "$f"; i=$((i+1)); done; }
snap_same() { local n=$1 i=0 f ok=1; for f in "${FILES[@]}"; do cmp -s "$SNAP/$n/$i" "$f" || ok=0; i=$((i+1)); done; echo $ok; }
state() { sed -n 's/^{"state":"\([^"]*\)".*/\1/p' "$STATEF"; }
reason() { sed -n 's/^{"state":"[^"]*","reason":"\([^"]*\)".*/\1/p' "$STATEF"; }
cache_purge() { rm -rf "$APP/var/cache/prod/twig"; install -d -m 755 -o clp -g clp "$APP/var/cache/prod/twig"; }
wait_for() { # seconds cmd...  -> 0 when cmd succeeds
  local t=$1 i=0; shift; while ! "$@" >/dev/null 2>&1; do i=$((i+1)); [ $i -gt "$t" ] && return 1; sleep 1; done; return 0; }
is_applied() { [ "$($P status --json | sed -n 's/.*"live":"\([a-z]*\)".*/\1/p')" = applied ]; }
is_unpatched() { [ "$($P status --json | sed -n 's/.*"live":"\([a-z]*\)".*/\1/p')" = unpatched ]; }
# page NAME PATH -> body on stdout
page() { curl -sk -b "/tmp/cj_$1" "$PANEL$2"; }
nlinks() { grep -c 'href="/phpctl/"' ; }
setup_users() { rmuser pt_admin; rmuser pt_user; mkuser pt_admin admin; mkuser pt_user user; login pt_admin >/dev/null; login pt_user >/dev/null; }
cleanup_users() { rmuser pt_admin; rmuser pt_user; rm -f /tmp/cj_pt_*; }
