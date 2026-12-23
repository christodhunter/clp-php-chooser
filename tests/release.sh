#!/usr/bin/env bash
# Release tarball and bootstrap installer (scripts/get-clp-phpctl.sh). Run in the container as root, with a tarball built on
# the host first (scripts/build-release.sh). It uninstalls the add-on, reinstalls it from the tarball (cli-only, with web,
# upgrade, uninstall) and leaves CLI + web add-on installed. The panel and the wp8x sites must stay up throughout.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0; FAIL=0
check()  { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "PASS | $1 | $2 | $3"; else FAIL=$((FAIL+1)); echo "FAIL | $1 | $2 | $3"; fi; }
summary() { echo "passed=$PASS failed=$FAIL"; [ "$FAIL" -eq 0 ]; }
VER=$(head -1 "$here/VERSION"); NAME=clp-phpctl-$VER.tar.gz
W=$(mktemp -d /root/reltest.XXXXXX); SRV=""
trap '[ -z "$SRV" ] || kill "$SRV" 2>/dev/null; rm -rf "$W"; rm -f /etc/clp-phpctl/clp-phpctl.conf /var/lib/clp-phpctl/reltest.keep' EXIT
if [ ! -f "$here/dist/$NAME" ] || [ ! -f "$here/dist/install.sh" ]; then echo "FAIL | dist/$NAME or dist/install.sh missing: run scripts/build-release.sh on the host"; echo "passed=0 failed=1"; exit 1; fi
cp "$here/dist/$NAME" "$here/dist/$NAME.sha256" "$here/scripts/get-clp-phpctl.sh" "$here/dist/install.sh" "$W/"
TB=$W/$NAME; SHA=$(awk '{print $1}' "$TB.sha256")
GET() { bash "$W/get-clp-phpctl.sh" "$@" >"$W/out.txt" 2>&1; }
has() { grep -qF -- "$1" "$W/out.txt" && echo yes || { echo no; sed 's/^/    | /' "$W/out.txt" >&2; }; }
sha() { sha256sum "$1" | awk '{print $1}'; }
panel() { curl -sk -o /dev/null -m 20 -w '%{http_code}' "https://127.0.0.1:8443$1"; }
sites() { # "200/8.2 200/8.3 200/8.5"
  local v body out=""
  for v in 8.2 8.3 8.5; do
    body=$(curl -sk -m 30 -w '\n%{http_code}' --connect-to "wp${v/./}.localhost:8444:127.0.0.1:443" "https://wp${v/./}.localhost:8444/")
    out+="${body##*$'\n'}/$(printf '%s' "$body" | grep -o 'Running PHP [0-9]*\.[0-9]*' | head -1 | awk '{print $3}') "
  done
  printf '%s' "${out% }"
}
SITES="200/8.2 200/8.3 200/8.5"
up() { check "$1: panel /login" 200 "$(panel /login)"; check "$1: WordPress sites" "$SITES" "$(sites)"; }
tmpdirs() { find /var/tmp -maxdepth 1 -name 'clp-phpctl-install.*' | wc -l; }
installed() { [ -e /usr/local/sbin/clp-phpctl ] && echo yes || echo no; }
webfiles() { [ -e /opt/clp-php-chooser ] && echo yes || echo no; }
VHOST=/home/clp/services/nginx/sites-enabled/cloudpanel.conf

echo "# --- tarball"
check "tarball matches its .sha256 file" 0 "$(cd "$W" && sha256sum -c "$NAME.sha256" >/dev/null 2>&1; echo $?)"
tar -tzvf "$TB" --numeric-owner >"$W/list"
check "every entry owned by 0/0" 0 "$(awk '$2!="0/0"' "$W/list" | wc -l)"
check "modes are 644 or 755 only" 0 "$(awk '$1!="-rw-r--r--" && $1!="-rwxr-xr-x" && $1!="drwxr-xr-x"' "$W/list" | wc -l)"
check "no tests, docker, test sites, reports or macOS metadata" 0 "$(tar -tzf "$TB" | grep -cE '/(tests|docker|test-sites|reports|backup-before-fix)/|/\._|DS_Store|__pycache__|Dockerfile|credentials')"
mkdir "$W/x"; tar -xzf "$TB" -C "$W/x"; R=$W/x/clp-phpctl-$VER
check "LICENSE is in the tarball" 0 "$([ -s "$R/LICENSE" ]; echo $?)"
check "tarball content equals the working tree" 0 "$(cd "$R" && find . -type f | while read -r f; do cmp -s "$f" "$here/$f" || echo "$f"; done | wc -l)"

REPO=christodhunter/clp-php-chooser; RELPATH=$REPO/releases/download/v$VER
stamp() { grep -c "^$1=\"$2\"\$" "$W/install.sh"; }
check "install.sh stamped: version, URL, sha256" "1 1 1" "$(stamp RELEASE_VERSION "$VER") $(stamp RELEASE_URL "https://github.com/$RELPATH/$NAME") $(stamp RELEASE_SHA256 "$SHA")"
check "install.sh differs from the source only in the three stamped lines" 3 "$(diff "$W/get-clp-phpctl.sh" "$W/install.sh" | grep -c '^>')"
check "install.sh is not in the tarball; the copy in it is unstamped" "0 1" "$(tar -tzf "$TB" | grep -cE '^[^/]+/(dist/)?install\.sh$') $(grep -c '^RELEASE_SHA256=""$' "$R/scripts/get-clp-phpctl.sh")"

echo "# --- start without the add-on"
check "remove existing add-on" 0 "$(bash "$here/src/uninstall.sh" >"$W/out.txt" 2>&1; echo $?)"
check "CLI absent" no "$(installed)"; check "web absent" no "$(webfiles)"
PRISTINE=$(sha $VHOST)
up "clean"

echo "# --- refusals (nothing may be installed)"
BAD=$(printf '0%.0s' $(seq 64))
GET "$TB" "$BAD" --with-web; check "checksum mismatch: exit" 1 "$?"; check "checksum mismatch: message" yes "$(has 'checksum mismatch')"
check "checksum mismatch: nothing installed" "no no" "$(installed) $(webfiles)"
cp "$TB" "$W/tampered.tar.gz"; printf x >>"$W/tampered.tar.gz"
GET "$W/tampered.tar.gz" "$SHA"; check "tampered tarball refused" 1 "$?"
GET "$TB"; check "missing sha256: usage error" 3 "$?"
GET; check "unstamped script without arguments: exit" 3 "$?"; check "unstamped message" yes "$(has 'not stamped with a release')"
bash "$W/install.sh" "$TB" >"$W/out.txt" 2>&1; check "stamped script, tarball without sha256: usage error" 3 "$?"
bash -s -- --help <"$W/install.sh" >"$W/out.txt" 2>&1; check "piped --help: exit" 0 "$?"; check "piped --help: text" yes "$(has '--allow-untested')"
# cut the piped script at several places, the worst being inside the last line
size=$(stat -c %s "$W/install.sh"); ran=0
for n in $((size/3)) $((size/2)) $((size-30)) $((size-12)) $((size-4)) $((size-2)); do
  head -c "$n" "$W/install.sh" | bash -s -- --with-web >"$W/out.txt" 2>&1
  grep -qE '^(Release|Installing|ERROR)' "$W/out.txt" && ran=$((ran+1))
done
check "truncated piped script never starts" 0 "$ran"
GET "$TB" abc; check "short sha256: usage error" 3 "$?"
GET "http://127.0.0.1:1/$NAME" "$SHA"; check "http URL refused" 3 "$?"
GET "$TB" "$SHA" --cli-only --with-web; check "conflicting options refused" 3 "$?"
cp -r "$R" "$W/clp-phpctl-$VER"; ln -s /etc/passwd "$W/clp-phpctl-$VER/link"
tar -czf "$W/link.tar.gz" -C "$W" "clp-phpctl-$VER"; rm -rf "$W/clp-phpctl-$VER"
GET "$W/link.tar.gz" "$(sha "$W/link.tar.gz")"; check "tarball with a symlink refused" 1 "$?"; check "symlink message" yes "$(has 'links or special files')"
tar -czf "$W/top.tar.gz" -C "$R" src
GET "$W/top.tar.gz" "$(sha "$W/top.tar.gz")"; check "unexpected top directory refused" 1 "$?"
check "refusals left nothing installed" "no no" "$(installed) $(webfiles)"
check "no temp directory left" 0 "$(tmpdirs)"

echo "# --- cli-only install"
GET "$TB" "$SHA"; check "install (default = cli-only): exit" 0 "$?"
check "version" "clp-phpctl $VER" "$(clp-phpctl --version)"
check "no web files" no "$(webfiles)"; check "vhost untouched" "$PRISTINE" "$(sha $VHOST)"
check "uninstaller installed" 0 "$([ -x /usr/local/sbin/clp-phpctl-uninstall ]; echo $?)"
check "status works" 0 "$(clp-phpctl status >/dev/null 2>&1; echo $?)"
check "no temp directory left after install" 0 "$(tmpdirs)"
up "cli-only"

echo "# --- add the web add-on"
GET "$TB" "$SHA" --with-web; check "with-web: exit" 0 "$?"
check "web files" yes "$(webfiles)"; check "one nginx block" 1 "$(grep -c '# BEGIN clp-php-chooser' $VHOST)"
check "anonymous /phpctl/ -> 302" 302 "$(panel /phpctl/)"
check "sockets and watcher active" 4 "$(systemctl is-active clp-phpctl-helper.socket clp-phpctl-web.socket clp-phpctl-patcher.path clp-phpctl-patcher.timer | grep -c '^active')"
check "nothing points into the temp directory" 0 "$(grep -rl 'clp-phpctl-install\|/workspace' /etc/systemd/system/clp-phpctl-* /etc/apt/apt.conf.d/99clp-phpctl /opt/clp-php-chooser /usr/local/lib/clp-phpctl 2>/dev/null | wc -l)"
up "with-web"

echo "# --- upgrade keeps configuration and state"
printf 'keep_states=7\n' >/etc/clp-phpctl/clp-phpctl.conf; : >/var/lib/clp-phpctl/reltest.keep
SEC=$(sha /etc/clp-phpctl/web.secret); BASE=$(sha /var/lib/clp-phpctl/cloudpanel-pref.sha256 2>/dev/null)
NEW=$VER.1; cp -r "$R" "$W/clp-phpctl-$NEW"; echo "$NEW" >"$W/clp-phpctl-$NEW/VERSION"
tar -czf "$W/new.tar.gz" -C "$W" "clp-phpctl-$NEW"
GET "$W/new.tar.gz" "$(sha "$W/new.tar.gz")" --cli-only; check "--cli-only refused while web is installed" 2 "$?"
check "version unchanged after refusal" "clp-phpctl $VER" "$(clp-phpctl --version)"
GET "$W/new.tar.gz" "$(sha "$W/new.tar.gz")"; check "upgrade (no option): exit" 0 "$?"; check "upgrade message" yes "$(has "Upgrading $VER")"
check "new version" "clp-phpctl $NEW" "$(clp-phpctl --version)"
check "config preserved" "keep_states=7" "$(cat /etc/clp-phpctl/clp-phpctl.conf)"
check "web secret preserved" "$SEC" "$(sha /etc/clp-phpctl/web.secret)"
check "state preserved" 0 "$([ -e /var/lib/clp-phpctl/reltest.keep ]; echo $?)"
check "pin baseline preserved" "$BASE" "$(sha /var/lib/clp-phpctl/cloudpanel-pref.sha256 2>/dev/null)"
check "still one nginx block" 1 "$(grep -c '# BEGIN clp-php-chooser' $VHOST)"
GET "$W/new.tar.gz" "$(sha "$W/new.tar.gz")"; check "same version again: exit" 0 "$?"
up "upgrade"

echo "# --- preflight: untested release (fake /etc/os-release in a private mount namespace)"
printf 'ID=ubuntu\nVERSION_ID="22.04"\nVERSION_CODENAME=jammy\n' >"$W/os-release"
fake() { unshare -m bash -c 'mount --bind "$1" "$(readlink -f /etc/os-release)" && shift && exec bash "$@"' _ "$W/os-release" "$W/get-clp-phpctl.sh" "$@" >"$W/out.txt" 2>&1; }
fake "$TB" "$SHA"; check "untested release without flag refused" 2 "$?"; check "warning shown" yes "$(has 'is untested')"
check "version unchanged" "clp-phpctl $NEW" "$(clp-phpctl --version)"
fake "$TB" "$SHA" --allow-untested; check "untested release with --allow-untested" 0 "$?"

echo "# --- https download"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost -addext subjectAltName=DNS:localhost,DNS:github.com -keyout "$W/k.pem" -out "$W/c.pem" >/dev/null 2>&1
mkdir -p "$W/www/$RELPATH" "$W/curl"; cp "$TB" "$W/www/"; cp "$TB" "$W/install.sh" "$W/www/$RELPATH/"
python3 -c 'import http.server,ssl,sys,functools
h=functools.partial(http.server.SimpleHTTPRequestHandler,directory=sys.argv[1])
s=http.server.ThreadingHTTPServer(("127.0.0.1",8765),h)
c=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(sys.argv[2],sys.argv[3])
s.socket=c.wrap_socket(s.socket,server_side=True); s.serve_forever()' "$W/www" "$W/c.pem" "$W/k.pem" >/dev/null 2>&1 &
SRV=$!; sleep 2
GET "https://localhost:8765/$NAME" "$SHA"; check "untrusted certificate refused" 1 "$?"
CURL_CA_BUNDLE=$W/c.pem GET "https://localhost:8765/$NAME" "$BAD"; check "https with wrong sha256 refused" 1 "$?"
CURL_CA_BUNDLE=$W/c.pem GET "https://localhost:8765/$NAME" "$SHA"; check "https install: exit" 0 "$?"
check "version after https install" "clp-phpctl $VER" "$(clp-phpctl --version)"

echo "# --- piped one-command install (dist/install.sh unchanged; curl sends github.com to the local server)"
printf 'connect-to = "github.com:443:localhost:8765"\n' >"$W/curl/.curlrc"
PIPE() { CURL_HOME=$W/curl CURL_CA_BUNDLE=$W/c.pem bash -c 'set -o pipefail; u=$1; shift; curl -fsSL "$u" | bash -s -- "$@"' _ "https://github.com/$RELPATH/install.sh" "$@" >"$W/out.txt" 2>&1; }
check "remove before piped install" 0 "$(clp-phpctl-uninstall >"$W/out.txt" 2>&1; echo $?)"
printf x >>"$W/www/$RELPATH/$NAME"
PIPE --with-web; check "piped, tampered download: exit" 1 "$?"; check "piped, tampered download: message" yes "$(has 'checksum mismatch')"
check "piped, tampered download: nothing installed" "no no" "$(installed) $(webfiles)"
cp "$TB" "$W/www/$RELPATH/"
PIPE; check "piped install (no options): exit" 0 "$?"; check "piped install: version" "clp-phpctl $VER" "$(clp-phpctl --version)"
check "piped install: cli only" no "$(webfiles)"
PIPE --with-web; check "piped --with-web: exit" 0 "$?"; check "piped --with-web: web files" yes "$(webfiles)"
CURL_HOME=$W/curl CURL_CA_BUNDLE=$W/c.pem bash "$W/install.sh" >"$W/out.txt" 2>&1; check "downloaded install.sh run as a file: exit" 0 "$?"
check "no temp directory left after piped installs" 0 "$(tmpdirs)"
up "piped"
kill "$SRV"; SRV=""

echo "# --- uninstall"
: >/etc/apt/preferences.d/10-clp-phpctl-0.0.pref
check "uninstall refused while a version is pinned elsewhere" 2 "$(clp-phpctl-uninstall >"$W/out.txt" 2>&1; echo $?)"
rm -f /etc/apt/preferences.d/10-clp-phpctl-0.0.pref
check "--web-only: exit" 0 "$(clp-phpctl-uninstall --web-only >"$W/out.txt" 2>&1; echo $?)"
check "web gone, CLI kept" "no yes" "$(webfiles) $(installed)"
check "vhost byte-identical to before the install" "$PRISTINE" "$(sha $VHOST)"
up "web removed"
GET "$TB" "$SHA" --with-web; check "reinstall with web" 0 "$?"
check "full uninstall: exit" 0 "$(clp-phpctl-uninstall >"$W/out.txt" 2>&1; echo $?)"
check "CLI and web gone" "no no" "$(installed) $(webfiles)"
check "libraries and uninstaller gone" 0 "$(ls -d /usr/local/lib/clp-phpctl /usr/local/sbin/clp-phpctl* /etc/logrotate.d/clp-phpctl 2>/dev/null | wc -l)"
check "units gone" 0 "$(ls /etc/systemd/system | grep -c clp-phpctl)"
check "config and state kept" "0 0" "$([ -e /etc/clp-phpctl/clp-phpctl.conf ]; echo $?) $([ -e /var/lib/clp-phpctl/reltest.keep ]; echo $?)"
check "vhost byte-identical after uninstall" "$PRISTINE" "$(sha $VHOST)"
up "uninstalled"

echo "# --- leave CLI + web installed"
GET "$TB" "$SHA" --with-web; check "final reinstall" 0 "$?"
up "final"
summary
