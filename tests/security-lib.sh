#!/usr/bin/env bash
# Shared helpers for tests/security-*.sh (run inside the clp-test container as root).
. "$(dirname "${BASH_SOURCE[0]}")/web-lib.sh"
ST=/var/lib/clp-phpctl
PINF=/etc/apt/preferences.d/10-clp-phpctl-8.3.pref
SURYLIST=/etc/apt/sources.list.d/php-sury.list
KEYF=/etc/apt/keyrings/clp-phpctl-sury.gpg
HELPER_SOCK=/run/clp-phpctl/helper.sock
HELPER_CONF=/etc/clp-phpctl/helper.conf
CLP=${CLP:-/usr/local/sbin/clp-phpctl}

pkgv83() { dpkg-query -W -f '${Version}' php8.3-fpm; }
pkgset83() { dpkg-query -W -f '${Package} ${Version}\n' 'php8.3*' | sort | md5sum | cut -d' ' -f1; }
src83() { "$CLP" status --json | python3 -c 'import json,sys
for v in json.load(sys.stdin)["versions"]:
    if v["version"]=="8.3": print(v["source"])'; }
file_state() { if [ -e "$1" ]; then echo "present:$(sha256sum "$1" | cut -c1-16)"; else echo absent; fi; }
site83() { curl -sk --resolve test-php.local:443:127.0.0.1 https://test-php.local/ | tr '\n' ' ' | cut -c1-160; }
kill_sleepers() { pkill -f '^sleep 3600$' 2>/dev/null || true; }

# start_paused PHASE CMD... : run the CLI in the background with the pause hook, wait until it reached PHASE
CLI_PID=""
start_paused() {
  local ph=$1; shift
  rm -f "$ST/test-paused-$ph"
  # background jobs of a non-interactive shell ignore SIGINT; reset it so the CLI sees the signal like from a terminal
  CLP_PHPCTL_TEST_PAUSE_AFTER=$ph python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' "$@" >/tmp/sec-cli.out 2>&1 &
  CLI_PID=$!
  local i
  for i in $(seq 1 240); do [ -f "$ST/test-paused-$ph" ] && return 0; kill -0 "$CLI_PID" 2>/dev/null || return 1; sleep 1; done
  return 1
}

# helper_call JSON -> response line (as root over the helper socket)
helper_call() {
  python3 - "$1" <<'P'
import socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(900); s.connect("/run/clp-phpctl/helper.sock")
s.sendall(sys.argv[1].encode() + b"\n")
buf = b""
while not buf.endswith(b"\n"):
    d = s.recv(65536)
    if not d: break
    buf += d
sys.stdout.write(buf.decode())
P
}
jsonget() { python3 -c 'import sys,json
d=json.load(sys.stdin)
for k in sys.argv[1].split("."):
    d=d.get(k) if isinstance(d,dict) else None
print("" if d is None else d)' "$1" 2>/dev/null; }

# a clean 8.3 means: CloudPanel build, no pin, no journal
assert_clean83() { # LABEL BUILD
  check "$1: 8.3 build is exactly CloudPanel's" "$2" "$(pkgv83)"
  check "$1: source cloudpanel" cloudpanel "$(src83)"
  check "$1: no live pin" absent "$(file_state "$PINF")"
  check "$1: no journal left" absent "$(file_state "$ST/8.3/pending.json")"
}
