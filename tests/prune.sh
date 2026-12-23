#!/usr/bin/env bash
# M6: retention of saved states, `clp-phpctl prune`, state disk usage in status/doctor, logrotate config.
# Part 1 uses fabricated states in a private state directory (CLP_PHPCTL_STATE); part 2 does one real
# switch/rollback of 8.3 with keep_states=2 to show the automatic prune keeps what rollback needs.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/security-lib.sh"
T=$(mktemp -d /tmp/prune-test.XXXXXX)
S=$T/state; mkdir -p "$S"
export CLP_PHPCTL_STATE=$S CLP_PHPCTL_CONF=$T/clp-phpctl.conf CLP_PHPCTL_HELPER_CONF=$T/none.conf
REALCONF=/etc/clp-phpctl/clp-phpctl.conf
trap 'rm -rf "$T"; rm -f "$REALCONF.test-backup"; [ -f "$REALCONF.test-created" ] && rm -f "$REALCONF" "$REALCONF.test-created"; true' EXIT

mk() { # VER TS SOURCE [flags: complete rolled_back]  -> fabricated state with a 100 KB "deb"
  local d=$S/$1/$2; mkdir -p "$d/debs" "$d/ini"; head -c 102400 /dev/zero >"$d/debs/php$1-cli_x_all.deb"
  printf '%s\n' "$3" >"$d/source"; : >"$d/extensions.txt"; shift 3
  for f in "$@"; do : >"$d/$f"; done
}
have() { [ -d "$S/$1/$2" ] && echo y || echo n; }
list() { local t; for t in $(ls -1 "$S/$1" 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}$'); do [ -d "$S/$1/$t" ] && [ ! -L "$S/$1/$t" ] && printf '%s ' "$t"; done | sed 's/ $//'; }
pending() { # VER TS KIND : journal in the format journal_flush writes
  printf '{\n  "version": "%s",\n  "kind": "%s",\n  "target": "sury",\n  "state_dir": "%s/%s/%s",\n  "phase": "install",\n  "pin_existed": "0",\n  "list_existed": "0",\n  "list_touched": "0",\n  "started": "2026-01-01 00:00:00"\n}\n' "$1" "${3:-switch}" "$S" "$1" "$2" >"$S/$1/pending.json"
}
current() { printf '{\n  "version": "%s",\n  "source": "sury",\n  "state_dir": "%s/%s/%s",\n  "ext_file": "%s/%s/%s/extensions.expected"\n}\n' "$1" "$S" "$1" "$2" "$S" "$1" "$2" >"$S/$1/current.json"; }
reset() { rm -rf "$S"; mkdir -p "$S"; }

echo "# --- defaults, keep N, newest survive"
reset
for i in 1 2 3 4 5 6 7 8; do mk 8.3 2026010$i-000000 sury complete; done
"$CLP" prune --dry-run >/tmp/prune.out 2>&1; check "dry run exit" 0 "$?"
check "dry run deletes nothing" 8 "$(list 8.3 | wc -w)"
checkg "dry run lists the 3 oldest" "*would delete php8.3 20260101-000000*" "$(cat /tmp/prune.out)"
check "dry run json: dry_run true, 3 candidates" "True 3" "$("$CLP" prune --dry-run --json | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["dry_run"], len(d["deleted"]))')"
"$CLP" prune >/dev/null 2>&1; check "prune exit" 0 "$?"
check "default keeps the newest 5" "20260104-000000 20260105-000000 20260106-000000 20260107-000000 20260108-000000" "$(list 8.3)"
check "second run is a no-op" 0 "$("$CLP" prune --json | python3 -c 'import sys,json; print(len(json.load(sys.stdin)["deleted"]))')"

echo "# --- --keep and the config file"
"$CLP" prune --keep 2 >/dev/null 2>&1; check "--keep 2" "20260107-000000 20260108-000000" "$(list 8.3)"
for i in 1 2 3 4 5 6; do mk 8.3 2026020$i-000000 sury complete; done
printf 'keep_states=3\n' >"$CLP_PHPCTL_CONF"
"$CLP" prune >/dev/null 2>&1; check "keep_states=3 from clp-phpctl.conf" 3 "$(list 8.3 | wc -w)"
rm -f "$CLP_PHPCTL_CONF"; printf 'state_warn_mb=9\nkeep_states = 4\n' >"$CLP_PHPCTL_HELPER_CONF"
for i in 1 2 3; do mk 8.3 2026030$i-000000 sury complete; done
"$CLP" prune >/dev/null 2>&1; check "keep_states=4 from helper.conf (fallback)" 4 "$(list 8.3 | wc -w)"
printf 'keep_states=2\n' >"$CLP_PHPCTL_CONF"; for i in 1 2 3; do mk 8.3 2026040$i-000000 sury complete; done
"$CLP" prune --keep 3 >/dev/null 2>&1; check "--keep overrides the conf" 3 "$(list 8.3 | wc -w)"
rm -f "$CLP_PHPCTL_CONF" "$CLP_PHPCTL_HELPER_CONF"
for a in "--keep 0" "--keep abc" "--keep 101" "--keep" "--bogus"; do "$CLP" prune $a >/dev/null 2>&1; check "usage error: prune $a" 3 "$?"; done

echo "# --- the rollback target survives (newest N all rolled back -> older complete state is the target)"
reset
for i in 1 2 3 4 5 6; do mk 8.3 2026010$i-000000 cloudpanel complete; done
for i in 4 5 6; do : >"$S/8.3/2026010$i-000000/rolled_back"; done
"$CLP" prune --keep 2 >/dev/null 2>&1
check "target = newest complete state without rolled_back (0103) survives" y "$(have 8.3 20260103-000000)"
check "its newer rolled-back neighbours (keep 2) survive" "y y" "$(have 8.3 20260105-000000) $(have 8.3 20260106-000000)"
check "older ones are gone" "n n n" "$(have 8.3 20260101-000000) $(have 8.3 20260102-000000) $(have 8.3 20260104-000000)"
check "prune left what rollback picks" 20260103-000000 "$(. /usr/local/lib/clp-phpctl/common.sh; . /usr/local/lib/clp-phpctl/detect.sh; . /usr/local/lib/clp-phpctl/prune.sh; rollback_target 8.3)"

echo "# --- a journal-referenced state survives, even old and incomplete"
reset
for i in 1 2 3 4 5; do mk 8.3 2026010$i-000000 sury complete; done
mk 8.3 20250101-000000 sury            # incomplete (no 'complete'), referenced by the journal
mk 8.3 20250102-000000 sury            # incomplete, referenced by nothing
pending 8.3 20250101-000000 switch
"$CLP" prune --keep 1 >/dev/null 2>&1
check "journal state (incomplete, ancient) survives" y "$(have 8.3 20250101-000000)"
check "unreferenced incomplete state is removed" n "$(have 8.3 20250102-000000)"
check "pending.json untouched" present "$([ -f "$S/8.3/pending.json" ] && echo present || echo absent)"
reset
for i in 1 2 3 4 5; do mk 8.3 2026010$i-000000 sury complete; done
pending 8.3 20260101-000000 rollback
"$CLP" prune --keep 1 >/dev/null 2>&1
check "journal of an interrupted rollback keeps its state" y "$(have 8.3 20260101-000000)"
check "newest + (rollback target = newest here)" y "$(have 8.3 20260105-000000)"
echo "# --- current.json state and the CloudPanel baseline survive"
reset
for i in 1 2 3 4 5 6; do mk 8.3 2026010$i-000000 sury complete; done
mk 8.3 20251201-000000 cloudpanel complete
current 8.3 20260102-000000
"$CLP" prune --keep 1 >/dev/null 2>&1
check "current.json state survives" y "$(have 8.3 20260102-000000)"
check "newest CloudPanel-source state (extension baseline) survives" y "$(have 8.3 20251201-000000)"
check "rest is gone" "n n n n" "$(have 8.3 20260101-000000) $(have 8.3 20260103-000000) $(have 8.3 20260104-000000) $(have 8.3 20260105-000000)"
check "protected + kept reported in json" "True" "$("$CLP" prune --dry-run --json --keep 1 | python3 -c 'import sys,json; d=json.load(sys.stdin); print(len(d["kept_protected"])>=1 or len(d["deleted"])==0)')"

echo "# --- versions are independent; hostile directory names are ignored"
reset
for i in 1 2 3; do mk 8.3 2026010$i-000000 sury complete; mk 8.2 2026010$i-000000 sury complete; done
mkdir -p "$S/8.3/not-a-state" "$S/8.3/20260101-000000x"; ln -s /etc "$S/8.3/20250505-000000"
"$CLP" prune --keep 1 >/dev/null 2>&1
check "both versions pruned to 1 (+ their rollback target = newest)" "1 1" "$(list 8.3 | wc -w | tr -d ' ') $(list 8.2 | wc -w | tr -d ' ')"
check "odd directory names left alone" "y y" "$([ -d "$S/8.3/not-a-state" ] && echo y || echo n) $([ -d "$S/8.3/20260101-000000x" ] && echo y || echo n)"
check "symlinked 'state' not followed, /etc intact" "y y" "$([ -L "$S/8.3/20250505-000000" ] && echo y || echo n) $([ -f /etc/passwd ] && echo y || echo n)"

echo "# --- disk usage in status and doctor"
reset
for i in 1 2 3; do mk 8.3 2026010$i-000000 sury complete; done
head -c 3145728 /dev/zero >"$S/8.3/20260101-000000/debs/big.deb"
check "status json: saved_states for 8.3" 3 "$("$CLP" status --json | python3 -c 'import sys,json; print([v for v in json.load(sys.stdin)["versions"] if v["version"]=="8.3"][0]["saved_states"])')"
check "status json: state_kb >= 3072" True "$("$CLP" status --json | python3 -c 'import sys,json; d=json.load(sys.stdin); print([v for v in d["versions"] if v["version"]=="8.3"][0]["state_kb"]>=3072 and d["state_total_kb"]>=3072)')"
checkg "status text shows saved states" "*saved states: 3 (3 MB)*" "$("$CLP" status | grep -A1 '^8.3')"
checkg "status text total line" "saved states total: *MB in $S*" "$("$CLP" status | tail -1)"
printf 'state_warn_mb=2\n' >"$CLP_PHPCTL_CONF"
checkg "doctor WARNs above the threshold" "WARN  state_disk*saved states use 3 MB*warn above 2 MB*prune*" "$("$CLP" doctor | grep state_disk)"
check "doctor json level WARN" WARN "$("$CLP" doctor --json | python3 -c 'import sys,json; print([c for c in json.load(sys.stdin)["checks"] if c["id"]=="state_disk"][0]["level"])')"
printf 'state_warn_mb=500\n' >"$CLP_PHPCTL_CONF"
checkg "doctor PASS below the threshold" "PASS  state_disk*" "$("$CLP" doctor | grep state_disk)"
rm -f "$CLP_PHPCTL_CONF"
"$CLP" prune --keep 1 >/dev/null 2>&1
check "after prune the 3 MB state is gone" n "$(have 8.3 20260101-000000)"

echo "# --- logrotate"
unset CLP_PHPCTL_STATE CLP_PHPCTL_CONF CLP_PHPCTL_HELPER_CONF
CFG=/etc/logrotate.d/clp-phpctl
check "installed by install.sh" yes "$([ -f $CFG ] && echo yes || echo no)"
check "identical to the shipped file" yes "$(cmp -s $CFG /workspace/src/logrotate/clp-phpctl && echo yes || echo no)"
for l in clp-phpctl.log clp-phpctl-helper.log clp-phpctl-patcher.log; do check "covers /var/log/$l" 1 "$(grep -c "/var/log/$l" $CFG)"; done
checkg "weekly rotation" "*weekly*" "$(grep -E '^\s+weekly' $CFG | tr -s ' ')"
check "rotate 8, compress, create 0600 root root" "3" "$(grep -cE '^\s+(rotate 8|compress|create 0600 root root)\s*$' $CFG)"
logrotate -d $CFG >/tmp/lr.out 2>&1; check "logrotate -d accepts the config" 0 "$?"
mkdir -p $T/log; for l in clp-phpctl.log clp-phpctl-helper.log clp-phpctl-patcher.log; do echo "line $l" >$T/log/$l; chmod 644 $T/log/$l; done
sed "s#/var/log/#$T/log/#g" $CFG >$T/lr.conf
logrotate -f -s $T/lr.state $T/lr.conf >/tmp/lr2.out 2>&1; check "forced rotation exit" 0 "$?"
check "rotated copies exist" 3 "$(ls $T/log/*.1 2>/dev/null | wc -l)"
check "new logs are 600 root:root and empty" "600 root:root 0" "$(stat -c '%a %U:%G %s' $T/log/clp-phpctl.log)"
for l in clp-phpctl.log clp-phpctl-helper.log clp-phpctl-patcher.log; do echo "again $l" >$T/log/$l; done
logrotate -f -s $T/lr.state $T/lr.conf >/dev/null 2>&1; check "second rotation compresses the first" 3 "$(ls $T/log/*.2.gz 2>/dev/null | wc -l)"

echo "# --- real switch and rollback with automatic prune (8.3 -> sury -> rollback), keep_states=2"
[ -f "$REALCONF" ] && cp -p "$REALCONF" "$REALCONF.test-backup" || : >"$REALCONF.test-created"
printf 'keep_states=2\n' >"$REALCONF"
[ "$(src83)" = cloudpanel ] || "$CLP" switch 8.3 cloudpanel --yes >/dev/null 2>&1
RS=$ST/8.3
for i in 1 2 3 4; do mk_real=$RS/2020010$i-000000; mkdir -p $mk_real/debs; echo cloudpanel >$mk_real/source; : >$mk_real/complete; done
B=$(pkgv83)
out=$("$CLP" switch 8.3 sury --yes 2>&1); check "real switch to sury" 0 "$?"
checkg "switch says it pruned" "*pruned*old saved state*" "$out"
check "fabricated ancient states gone" "0" "$(ls -d $RS/2020* 2>/dev/null | wc -l)"
check "saved states per version <= keep + protected" True "$(ls -d $RS/[0-9]*-[0-9]* | wc -l | python3 -c 'import sys; print(int(sys.stdin.read())<=4)')"
NEW=$(ls -1 $RS | grep -E '^[0-9]{8}-[0-9]{6}$' | sort | tail -1)
check "newest state (the rollback target) exists and is complete" y "$([ -f $RS/$NEW/complete ] && echo y || echo n)"
check "now on sury" sury "$(src83)"
"$CLP" rollback 8.3 >/dev/null 2>&1; check "rollback still works after pruning" 0 "$?"
check "back on CloudPanel's exact build" "$B" "$(pkgv83)"
check "doctor passes" PASS "$("$CLP" doctor --json | jsonget result)"
rm -f "$REALCONF"; [ -f "$REALCONF.test-backup" ] && mv "$REALCONF.test-backup" "$REALCONF"; rm -f "$REALCONF.test-created"
summary
