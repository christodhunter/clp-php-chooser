#!/usr/bin/env bash
# M5: the audit logs say WHICH admin acted. The panel user name comes from the auth_request subrequest (auth.php ->
# nginx auth_request_set -> X-Phpctl-User), is validated in the web service and again in the helper, and a
# client-sent X-Phpctl-User is overwritten by nginx. CLI runs record the unix user (the sudo user when present).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/security-lib.sh"
AUD=/var/log/clp-phpctl-helper.log
CLILOG=/var/log/clp-phpctl.log
U=m5_admin
trap 'rmuser $U' EXIT
rmuser $U; mkuser $U admin >/dev/null; login $U >/dev/null
J=/tmp/cj_$U
SID=$(sid_of $U)

newaud() { tail -n +"$(( ${1} + 1 ))" "$AUD"; }                       # helper audit lines after line N
field() { python3 -c 'import sys,json
for l in sys.stdin:
    d=json.loads(l)
    if d.get("action")==sys.argv[1]: print(d.get(sys.argv[2]) if d.get(sys.argv[2]) is not None else ""); break' "$1" "$2"; }

echo "# --- the block and auth.php"
check "block forwards the auth subrequest's user (auth_request_set)" 1 "$(grep -c 'auth_request_set \$phpctl_user \$upstream_http_x_phpctl_user' /workspace/src/nginx/phpctl.block.conf)"
check "block sets X-Phpctl-User for the upstream (replaces a client value)" 1 "$(grep -c 'proxy_set_header X-Phpctl-User \$phpctl_user' /workspace/src/nginx/phpctl.block.conf)"
check "installed vhost carries both lines" 2 "$(sed -n '/# BEGIN clp-php-chooser/,/# END clp-php-chooser/p' /home/clp/services/nginx/sites-enabled/cloudpanel.conf | grep -c 'phpctl_user')"
check "auth.php never reads a client header for the actor" 0 "$(grep -c 'HTTP_X_PHPCTL' /workspace/src/auth/auth.php)"

echo "# --- through nginx with a real admin session: the actor is the session's user"
n0=$(wc -l <"$AUD")
check "GET status via nginx" 200 "$(req $U /phpctl/api/status)"
check "actor in the helper audit line" "panel:$U" "$(newaud $n0 | field status actor)"
check "audit line holds no session id" 0 "$(newaud $n0 | grep -c "$SID")"

echo "# --- a client-sent X-Phpctl-User is ignored (nginx overwrites it)"
n0=$(wc -l <"$AUD")
check "GET status with a fake actor header" 200 "$(req $U /phpctl/api/status -H 'X-Phpctl-User: evil_admin')"
check "audit actor is still the real user" "panel:$U" "$(newaud $n0 | field status actor)"
check "fake name never reached the audit log" 0 "$(newaud $n0 | grep -c evil_admin)"
n0=$(wc -l <"$AUD")
req $U /phpctl/api/jobs -H 'X-Phpctl-User: root' -H 'X-Phpctl-User: another' >/dev/null
check "two fake headers: real user again" "panel:$U" "$(newaud $n0 | field jobs actor)"
check "without a session the fake header gets nowhere (302 to login)" 302 "$(req none /phpctl/api/status -H 'X-Phpctl-User: evil_admin')"
check "no helper call was made for it" 0 "$(newaud $n0 | grep -c evil_admin)"

echo "# --- web service: the header is validated (direct socket, as if nginx forwarded something odd)"
wsock() { curl -s --unix-socket /run/clp-phpctl/web.sock -o /dev/null -w '%{http_code}' -H "Cookie: cloudpanel=$SID" "$@" http://localhost/phpctl/api/jobs; }
n0=$(wc -l <"$AUD"); check "valid name accepted" 200 "$(wsock -H 'X-Phpctl-User: alice.b@example+x')"; check "  actor" "panel:alice.b@example+x" "$(newaud $n0 | field jobs actor)"
n0=$(wc -l <"$AUD"); wsock -H 'X-Phpctl-User: bad name; rm -rf /' >/dev/null; check "name with space/semicolon becomes unknown" "panel:unknown" "$(newaud $n0 | field jobs actor)"
n0=$(wc -l <"$AUD"); wsock -H "X-Phpctl-User: $(head -c 100 /dev/zero | tr '\0' a)" >/dev/null; check "100 char name becomes unknown" "panel:unknown" "$(newaud $n0 | field jobs actor)"
n0=$(wc -l <"$AUD"); wsock >/dev/null; check "no header: unknown" "panel:unknown" "$(newaud $n0 | field jobs actor)"

echo "# --- helper: the actor field is validated again; root callers without one are unix:root"
n0=$(wc -l <"$AUD"); helper_call '{"action":"jobs","args":{},"actor":"carol"}' >/dev/null; check "actor field" "panel:carol" "$(newaud $n0 | field jobs actor)"
n0=$(wc -l <"$AUD"); helper_call '{"action":"jobs","args":{},"actor":"ca rol\nx"}' >/dev/null; check "invalid actor field" "panel:unknown" "$(newaud $n0 | field jobs actor)"
n0=$(wc -l <"$AUD"); helper_call '{"action":"jobs","args":{},"actor":{"a":1}}' >/dev/null; check "non-string actor" "panel:unknown" "$(newaud $n0 | field jobs actor)"
n0=$(wc -l <"$AUD"); helper_call '{"action":"jobs","args":{}}' >/dev/null; check "no actor from a root peer" "unix:root" "$(newaud $n0 | field jobs actor)"
n0=$(wc -l <"$AUD"); helper_call '{"action":"jobs","args":{"actor":"x"}}' >/dev/null; checkg "actor inside args is rejected, not used" "error:bad_request" "$(newaud $n0 | field jobs result)"

echo "# --- a job started from the page: actor + action + version + job id in both logs"
TOK=$(curl -sk -b $J "$PANEL/phpctl/api/csrf" | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["token"])')
n0=$(wc -l <"$AUD"); c0=$(wc -l <"$CLILOG")
R=$(curl -sk -b $J -X POST -H "Origin: $PANEL" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK" -H 'X-Phpctl-User: evil_admin' -d '{"version":"8.3","source":"cloudpanel"}' "$PANEL/phpctl/api/switch")
JOB=$(echo "$R" | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["job"])')
check "job id returned" 32 "${#JOB}"
check "helper audit: actor" "panel:$U" "$(newaud $n0 | field switch actor)"
check "helper audit: job id" "$JOB" "$(newaud $n0 | field switch job)"
check "helper audit: version/source" "{'version': '8.3', 'source': 'cloudpanel'}" "$(newaud $n0 | field switch args)"
for i in $(seq 1 90); do st=$(helper_call "{\"action\":\"job\",\"args\":{\"id\":\"$JOB\"}}" | jsonget data.status); [ "$st" != running ] && break; sleep 1; done
check "job finished ok" ok "$st"
L=$(tail -n +"$((c0 + 1))" "$CLILOG" | grep '\[AUDIT\]' | grep "job=$JOB")
checkg "CLI audit line has the panel actor" "*actor=panel:$U via=unix:root action=switch ver=8.3 target=cloudpanel dry_run=0 job=$JOB result=ok exit=0*" "$L"
check "exactly one CLI audit line for the job" 1 "$(echo "$L" | grep -c .)"
check "fake header name not in any log" 0 "$(tail -n +"$((c0 + 1))" "$CLILOG" | grep -c evil_admin)"
n0=$(wc -l <"$AUD"); helper_call "{\"action\":\"job\",\"args\":{\"id\":\"$JOB\"},\"actor\":\"$U\"}" >/dev/null; check "job polling is attributed too (job id in the line)" "$JOB" "$(newaud $n0 | field job job)"

echo "# --- CLI runs: unix user, sudo user if present, panel actor only from the helper's env"
c0=$(wc -l <"$CLILOG"); "$CLP" switch 8.3 sury --dry-run >/dev/null 2>&1
checkg "plain root run" "*actor=unix:root via=unix:root action=plan ver=8.3 target=sury dry_run=1 job=- result=ok exit=0" "$(tail -n +"$((c0 + 1))" "$CLILOG" | grep '\[AUDIT\]' | tail -1)"
c0=$(wc -l <"$CLILOG"); SUDO_USER=alice "$CLP" switch 8.3 sury --dry-run >/dev/null 2>&1
checkg "sudo user is recorded" "*actor=unix:alice via=unix:alice action=plan*" "$(tail -n +"$((c0 + 1))" "$CLILOG" | grep '\[AUDIT\]' | tail -1)"
c0=$(wc -l <"$CLILOG"); SUDO_USER='al;ice $(id)' "$CLP" switch 8.3 sury --dry-run >/dev/null 2>&1
checkg "hostile SUDO_USER is stripped" "*actor=unix:aliceid via=unix:aliceid action=plan*" "$(tail -n +"$((c0 + 1))" "$CLILOG" | grep '\[AUDIT\]' | tail -1)"
c0=$(wc -l <"$CLILOG"); CLP_PHPCTL_ACTOR='panel:bob' "$CLP" prune --dry-run >/dev/null 2>&1
checkg "panel actor via env is kept, unix account stays visible" "*actor=panel:bob via=unix:root action=prune*result=ok exit=0" "$(tail -n +"$((c0 + 1))" "$CLILOG" | grep '\[AUDIT\]' | tail -1)"
c0=$(wc -l <"$CLILOG"); CLP_PHPCTL_ACTOR='panel:b ob;x' "$CLP" prune --dry-run >/dev/null 2>&1
checkg "malformed actor env falls back to the unix user" "*actor=unix:root via=unix:root action=prune*" "$(tail -n +"$((c0 + 1))" "$CLILOG" | grep '\[AUDIT\]' | tail -1)"
c0=$(wc -l <"$CLILOG"); "$CLP" switch 8.1 sury --dry-run >/dev/null 2>&1
checkg "a refused action is audited too (exit 2, failed)" "*action=plan ver=8.1 target=sury dry_run=1 job=- result=failed exit=2" "$(tail -n +"$((c0 + 1))" "$CLILOG" | grep '\[AUDIT\]' | tail -1)"
c0=$(wc -l <"$CLILOG"); "$CLP" rollback 8.0 --to 19990101-000000 >/dev/null 2>&1
checkg "rollback to a state that does not exist" "*action=rollback ver=8.0 target=- dry_run=0 job=- result=failed exit=2" "$(tail -n +"$((c0 + 1))" "$CLILOG" | grep '\[AUDIT\]' | tail -1)"
check "no password/cookie material in the logs" 0 "$(cat "$CLILOG" "$AUD" | grep -c -F "$(cat $WT/$U.pw)")"
summary
