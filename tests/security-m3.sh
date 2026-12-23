#!/usr/bin/env bash
# M3: the Sury key is fetched over https only, verified against a pinned fingerprint and installed as a
# dedicated signed-by keyring; the legacy keyring package is no longer used and only reported by doctor.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/security-lib.sh"
EXPECT=15058500A0235D97F5D10063B188E2B695BD4743
FPRF=/usr/local/lib/clp-phpctl/sury-key.fpr
LEGACYLIST='deb [signed-by=/usr/share/keyrings/debsuryorg-archive-keyring.gpg] https://packages.sury.org/php/ noble main'
snap() { { find /etc/apt -printf '%p %y %m %s\n' | sort; find /etc/apt -type f -exec sha256sum {} + | sort -k2; ls /var/lib/clp-phpctl/8.3; ls /etc/apt/trusted.gpg.d; } | sha256sum | cut -d' ' -f1; }
pkg_installed() { dpkg-query -W -f '${db:Status-Abbrev}' debsuryorg-archive-keyring 2>/dev/null | grep -q '^ii'; }
WORK=$(mktemp -d); trap 'kill_sleepers; rm -rf "$WORK"; rm -f "$SURYLIST" "$KEYF"; dpkg -P debsuryorg-archive-keyring >/dev/null 2>&1; true' EXIT
BUILD=$(pkgv83)
dpkg -P debsuryorg-archive-keyring >/dev/null 2>&1
rm -f "$SURYLIST" "$KEYF"

echo "# --- static"
check "pinned fingerprint file" "$EXPECT" "$(grep -Ev '^\s*(#|$)' /workspace/src/lib/sury-key.fpr | head -1)"
check "installed fpr file identical" yes "$(cmp -s /workspace/src/lib/sury-key.fpr $FPRF && echo yes || echo no)"
check "no 'dpkg -i' in the CLI" 0 "$(cat /workspace/src/lib/*.sh | grep -v '^[[:space:]]*#' | grep -c 'dpkg -i')"
check "no 'curl -L' / -fsSL in the CLI" 0 "$(cat /workspace/src/lib/*.sh | grep -Ec 'curl -[a-zA-Z]*L|fsSL')"
check "no code touches trusted.gpg.d (only doctor reads it, apt.sh only in a comment)" "doctor.sh" "$(cat /workspace/src/lib/*.sh >/dev/null; grep -l 'trusted.gpg.d' /workspace/src/lib/*.sh | while read -r f; do grep -v '^[[:space:]]*#' "$f" | grep -q 'trusted.gpg.d' && basename "$f"; done | tr '\n' ' ' | sed 's/ $//')"
check "helper/web never pass --accept-sury-key" 0 "$(grep -c 'accept-sury' /workspace/src/helper/*.py /workspace/src/web/*.py | awk -F: '{s+=$2} END{print s}')"

echo "# --- fingerprint mismatch aborts without changing anything"
printf '# wrong on purpose\nAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n' >"$WORK/wrong.fpr"
S0=$(snap)
# the real switch downloads the CloudPanel .debs for the pre-state before it reaches the key check; a transient
# network error there (seen once: "Connection refused" from the CDN) aborts earlier, so retry on that only
for _try in 1 2 3; do
  out=$(CLP_PHPCTL_SURY_FPR_FILE="$WORK/wrong.fpr" "$CLP" switch 8.3 sury --yes 2>&1); rc=$?
  case $out in *'Failed to fetch'*|*'Could not connect'*|*'Connection refused'*|*'Temporary failure'*) sleep 10 ;; *) break ;; esac
done
check "mismatch: exit code" 1 "$rc"
checkg "mismatch: clear error" '*fingerprint MISMATCH*' "$out"
check "mismatch: nothing changed under /etc/apt, state dir, trusted.gpg.d" "$S0" "$(snap)"
check "mismatch: no key installed" absent "$(file_state "$KEYF")"
check "mismatch: no list, no pin, no journal" "absent absent absent" "$(file_state "$SURYLIST") $(file_state "$PINF") $(file_state "$ST/8.3/pending.json")"
check "mismatch: packages unchanged" "$BUILD" "$(pkgv83)"
out=$(CLP_PHPCTL_SURY_FPR_FILE="$WORK/wrong.fpr" "$CLP" switch 8.3 sury --dry-run 2>&1); check "mismatch also aborts the dry-run" 1 "$?"
check "dry-run mismatch left no key" absent "$(file_state "$KEYF")"

echo "# --- --accept-sury-key (CLI only)"
out=$(CLP_PHPCTL_SURY_FPR_FILE="$WORK/wrong.fpr" "$CLP" switch 8.3 sury --dry-run --accept-sury-key=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB 2>&1); check "wrong accepted fingerprint still aborts" 1 "$?"
out=$(CLP_PHPCTL_SURY_FPR_FILE="$WORK/wrong.fpr" "$CLP" switch 8.3 sury --dry-run --accept-sury-key="$EXPECT" 2>&1); check "correct accepted fingerprint works (dry-run)" 0 "$?"
out=$("$CLP" switch 8.3 sury --dry-run --accept-sury-key=12345 2>&1); check "malformed --accept-sury-key is a usage error" 3 "$?"

echo "# --- https only"
out=$(CLP_PHPCTL_TEST_SURY_KEY_URL=http://packages.sury.org/php/apt.gpg "$CLP" switch 8.3 sury --dry-run 2>&1); check "http:// key URL refused (dry-run)" 1 "$?"
checkg "refusal is about the download" '*could not download the Sury key*' "$out"
check "no key installed" absent "$(file_state "$KEYF")"
out=$(CLP_PHPCTL_TEST_SURY_KEY_URL=http://packages.sury.org/php/apt.gpg "$CLP" switch 8.3 sury --yes 2>&1); check "http:// key URL refused (real switch)" 1 "$?"
check "real switch left nothing behind" "$S0" "$(snap)"
check "curl flags in the source" 1 "$(grep -c "curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --silent --show-error --max-time 30" /workspace/src/lib/apt.sh)"

echo "# --- fresh install: real switch 8.3 -> sury"
TG0=$(ls /etc/apt/trusted.gpg.d | md5sum)
"$CLP" switch 8.3 sury --yes >"$WORK/sw.out" 2>&1; check "switch exit code" 0 "$?"
check "8.3 is Sury's" sury "$(src83)"
check "key file mode/owner" "644 root:root" "$(stat -c '%a %U:%G' "$KEYF")"
check "key dir mode/owner" "755 root:root" "$(stat -c '%a %U:%G' /etc/apt/keyrings)"
check "installed key has the pinned fingerprint" "$EXPECT" "$(GNUPGHOME=$WORK gpg --batch --quiet --show-keys --with-colons "$KEYF" 2>/dev/null | awk -F: '$1=="pub"{p=1;next} $1=="fpr"&&p{print $10;p=0}')"
check "list content" "deb [arch=$(dpkg --print-architecture) signed-by=$KEYF] https://packages.sury.org/php/ $(. /etc/os-release; echo $VERSION_CODENAME) main" "$(cat "$SURYLIST")"
check "list mode/owner" "644 root:root" "$(stat -c '%a %U:%G' "$SURYLIST")"
check "legacy keyring package not installed" no "$(pkg_installed && echo yes || echo no)"
check "trusted.gpg.d untouched" "$TG0" "$(ls /etc/apt/trusted.gpg.d | md5sum)"
check "doctor PASS (no legacy warning)" 0 "$("$CLP" doctor >/dev/null 2>&1; echo $?)"
check "a second dry-run reuses the verified key (no download needed)" 0 "$(CLP_PHPCTL_TEST_SURY_KEY_URL=http://127.0.0.1:1/none "$CLP" switch 8.2 sury --dry-run >/dev/null 2>&1; echo $?)"
"$CLP" rollback 8.3 >/dev/null 2>&1; check "rollback exit code" 0 "$?"
assert_clean83 "after rollback" "$BUILD"

echo "# --- migration from the legacy setup (keyring package + old list)"
curl --proto '=https' --tlsv1.2 -fsS --max-time 60 -o "$WORK/legacy.deb" https://packages.sury.org/debsuryorg-archive-keyring.deb && dpkg -i "$WORK/legacy.deb" >/dev/null 2>&1
check "legacy keyring package installed for the test" yes "$(pkg_installed && echo yes || echo no)"
printf '%s\n' "$LEGACYLIST" >"$SURYLIST"; rm -f "$KEYF"
out=$("$CLP" doctor 2>&1); rc=$?
check "doctor WARNs about the legacy keyring" 1 "$rc"
checkg "warning says how to remove it" '*apt-get purge debsuryorg-archive-keyring*' "$out"
# a SIGTERM during the migration restores the legacy list byte for byte
start_paused pin_written "$CLP" switch 8.3 sury --yes; check "paused after the list was replaced" 0 "$?"
check "list replaced while paused" "no" "$([ "$(cat $SURYLIST)" = "$LEGACYLIST" ] && echo yes || echo no)"
kill -TERM "$CLI_PID"; wait "$CLI_PID"; kill_sleepers
check "legacy list restored by the trap" "$LEGACYLIST" "$(cat "$SURYLIST")"
check "no journal / pin" "absent absent" "$(file_state "$ST/8.3/pending.json") $(file_state "$PINF")"
"$CLP" switch 8.3 sury --yes >"$WORK/mig.out" 2>&1; check "migration switch exit code" 0 "$?"
check "list rewritten with signed-by=$KEYF" 1 "$(grep -c "signed-by=$KEYF" "$SURYLIST")"
check "no reference to the legacy keyring left in the list" 0 "$(grep -c debsuryorg "$SURYLIST")"
check "verified key installed" present "$(file_state "$KEYF" | cut -d: -f1)"
check "legacy package NOT removed automatically" yes "$(pkg_installed && echo yes || echo no)"
out=$("$CLP" doctor 2>&1); check "doctor still WARNs (exit 1)" 1 "$?"
checkg "doctor names the legacy package" '*WARN*sury_legacy_key*' "$out"
"$CLP" rollback 8.3 >/dev/null 2>&1; check "rollback exit code" 0 "$?"
assert_clean83 "after migration test" "$BUILD"
summary
