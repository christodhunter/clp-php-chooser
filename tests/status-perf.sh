#!/usr/bin/env bash
# `status --json` performance regression: the batched apt-cache path must give the same document as the unbatched
# reference path (CLP_PHPCTL_TEST_NO_PREFETCH), use few apt-cache calls and finish quickly. Read-only.
# Run inside clp-test as root.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/testmode.sh"; testmode_on     # the test hook only works while the marker exists (L8)
CLP=${CLP:-clp-phpctl}
MAX_SECONDS=${STATUS_MAX_SECONDS:-12}  # about 3 s on an idle 8-core container; 20 s before the batching
MAX_APT_CACHE=3
PASS=0; FAIL=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "PASS | $1 | $2 | $3"; else FAIL=$((FAIL+1)); echo "FAIL | $1 | $2 | $3"; fi; }
T=$(mktemp -d /tmp/status-perf.XXXXXX); trap 'rm -rf "$T"' EXIT
real=$(command -v apt-cache)
printf '#!/bin/sh\necho x >>%s/calls\nexec %s "$@"\n' "$T" "$real" >"$T/apt-cache"; chmod 755 "$T/apt-cache"

: >"$T/calls"
t0=$(date +%s%N); PATH="$T:$PATH" "$CLP" status --json >"$T/fast.json"; rc=$?; t1=$(date +%s%N)
ms=$(( (t1 - t0) / 1000000 )); calls=$(wc -l <"$T/calls")
echo "status --json: ${ms} ms, ${calls} apt-cache calls"
check "status exit code" 0 "$rc"
check "status finishes within ${MAX_SECONDS}s" yes "$([ "$ms" -le $((MAX_SECONDS * 1000)) ] && echo yes || echo "no: ${ms}ms")"
check "at most ${MAX_APT_CACHE} apt-cache calls" yes "$([ "$calls" -le $MAX_APT_CACHE ] && echo yes || echo "no: $calls")"

: >"$T/calls"
CLP_PHPCTL_TEST_NO_PREFETCH=1 PATH="$T:$PATH" "$CLP" status --json >"$T/ref.json"; rc=$?
check "reference exit code" 0 "$rc"
check "reference path really is unbatched" yes "$([ "$(wc -l <"$T/calls")" -gt $MAX_APT_CACHE ] && echo yes || echo no)"
# state_kb / state_total_kb come from du and could move only if something else writes state meanwhile
norm() { python3 -c 'import sys,json
d=json.load(open(sys.argv[1])); print(json.dumps(d,sort_keys=True,indent=1))' "$1"; }
norm "$T/fast.json" >"$T/fast.n"; norm "$T/ref.json" >"$T/ref.n"
check "status --json lists PHP versions" yes "$(grep -q '"version"' "$T/fast.n" && echo yes || echo no)"
check "batched output identical to unbatched" "" "$(diff "$T/ref.n" "$T/fast.n" | head -20)"
"$CLP" status >"$T/fast.txt"; CLP_PHPCTL_TEST_NO_PREFETCH=1 "$CLP" status >"$T/ref.txt"
check "human status identical too" "" "$(diff "$T/ref.txt" "$T/fast.txt" | head -20)"
echo "passed=$PASS failed=$FAIL"; [ "$FAIL" -eq 0 ]
