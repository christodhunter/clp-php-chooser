#!/usr/bin/env bash
# API flow as a real admin session through nginx (https://127.0.0.1:8443/phpctl/api/...). Does a REAL switch of 8.3 to sury and back.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/web-lib.sh"
U=admin_api_t
rmuser $U; mkuser $U admin >/dev/null
echo "login: $(login $U)"
J=/tmp/cj_$U
ORIGIN=$PANEL
jget() { python3 -c 'import sys,json
d=json.load(sys.stdin)
for k in sys.argv[1].split("."):
    d=d[int(k)] if isinstance(d,list) else d.get(k) if isinstance(d,dict) else None
print("" if d is None else (json.dumps(d) if isinstance(d,(dict,list,bool)) else d))' "$1" 2>/dev/null; }
tok() { curl -sk -b $J "$PANEL/phpctl/api/csrf" | jget data.token; }
TOK=$(tok)
post() { # path body [extra curl args] -> body (status in $CODE)
  local p=$1 b=$2; shift 2
  curl -sk -b $J -o /tmp/resp.json -w '%{http_code}' -X POST -H "Origin: $ORIGIN" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK" -d "$b" "$@" "$PANEL/phpctl/api/$p" > /tmp/code; CODE=$(cat /tmp/code); R=$(cat /tmp/resp.json); }
get() { curl -sk -b $J -w '\n%{http_code}' "$PANEL/phpctl/api/$1" > /tmp/g.out; CODE=$(tail -n1 /tmp/g.out); R=$(head -n -1 /tmp/g.out); }
site() { curl -sk --resolve test-php.local:443:127.0.0.1 https://test-php.local/ | tr '\n' ' ' | cut -c1-200; }
CODEF() { echo "$CODE"; }

echo "# --- read endpoints"
get status; r=$R; check "GET status HTTP" 200 "$CODE"
check "status lists 10 versions" 10 "$(echo "$r" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)["data"]["versions"]))')"
check "status 8.3 source" cloudpanel "$(echo "$r" | python3 -c 'import sys,json; print([v for v in json.load(sys.stdin)["data"]["versions"] if v["version"]=="8.3"][0]["source"])')"
check "status marks 8.1 and 8.4 panel_critical" "8.1,8.4" "$(echo "$r" | python3 -c 'import sys,json; print(",".join(v["version"] for v in json.load(sys.stdin)["data"]["versions"] if v["panel_critical"]))')"
reason() { echo "$1" | python3 -c 'import sys,json; print([v for v in json.load(sys.stdin)["data"]["versions"] if v["version"]==sys.argv[1]][0]["critical_reason"])' "$2"; }
checkg "status 8.1 reason: runs the panel" 'The panel itself runs on it*' "$(reason "$r" 8.1)"
checkg "status 8.4 reason: default CLI PHP" 'CloudPanel makes it the default command-line PHP*' "$(reason "$r" 8.4)"
check "status 8.3 has no reason" "" "$(reason "$r" 8.3)"
get doctor; r=$R; check "GET doctor HTTP" 200 "$CODE"; check "doctor result" PASS "$(echo "$r" | jget data.result)"
get jobs; r=$R; check "GET jobs HTTP" 200 "$CODE"
for f in app.js app.css; do check "static $f via nginx" 200 "$(req $U /phpctl/$f)"; done
check "served page has the doctor dialog" 1 "$(curl -sk -b /tmp/cj_$U $PANEL/phpctl/ | grep -c '<dialog id="doctor-dlg"')"
get job/00000000000000000000000000000000 >/dev/null; check "unknown job id" 404 "$CODE"
get job/not-a-job >/dev/null; check "bad job id" 400 "$CODE"

echo "# --- CSRF / origin / content-type over nginx"
CODE=$(curl -sk -b $J -o /dev/null -w '%{http_code}' -X POST -H "Origin: $ORIGIN" -H 'Content-Type: application/json' -d '{"version":"8.3","source":"sury"}' $PANEL/phpctl/api/plan); check "POST without CSRF token" 403 "$CODE"
CODE=$(curl -sk -b $J -o /dev/null -w '%{http_code}' -X POST -H "Origin: $ORIGIN" -H 'Content-Type: application/json' -H 'X-CSRF-Token: deadbeef' -d '{"version":"8.3","source":"sury"}' $PANEL/phpctl/api/plan); check "POST with wrong CSRF token" 403 "$CODE"
CODE=$(curl -sk -b $J -o /dev/null -w '%{http_code}' -X POST -H "Origin: https://evil.example" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK" -d '{"version":"8.3","source":"sury"}' $PANEL/phpctl/api/plan); check "POST with foreign Origin" 403 "$CODE"
CODE=$(curl -sk -b $J -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK" -d '{"version":"8.3","source":"sury"}' $PANEL/phpctl/api/plan); check "POST without Origin" 403 "$CODE"
CODE=$(curl -sk -b $J -o /dev/null -w '%{http_code}' -X POST -H "Origin: $ORIGIN" -H 'Content-Type: text/plain' -H "X-CSRF-Token: $TOK" -d '{"version":"8.3","source":"sury"}' $PANEL/phpctl/api/plan); check "POST with text/plain" 415 "$CODE"
CODE=$(curl -sk -b $J -o /dev/null -w '%{http_code}' -X POST -H "Origin: $ORIGIN" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK" --data-binary "@/dev/zero" --max-filesize 1 -m 2 $PANEL/phpctl/api/plan 2>/dev/null); echo "    (infinite body attempt returned: ${CODE:-none})"
CODE=$(head -c 20000 /dev/zero | tr '\0' 'a' | curl -sk -b $J -o /dev/null -w '%{http_code}' -X POST -H "Origin: $ORIGIN" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK" --data-binary @- $PANEL/phpctl/api/plan); check "POST 20 KB body (nginx limit 8k)" 413 "$CODE"
# CSRF token of another session must not work
J2=/tmp/cj_other; rm -f $J2; mkuser admin_api_t2 admin >/dev/null; login admin_api_t2 >/dev/null
TOK2=$(curl -sk -b /tmp/cj_admin_api_t2 $PANEL/phpctl/api/csrf | jget data.token)
CODE=$(curl -sk -b $J -o /dev/null -w '%{http_code}' -X POST -H "Origin: $ORIGIN" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOK2" -d '{"version":"8.3","source":"sury"}' $PANEL/phpctl/api/plan); check "token from another admin session" 403 "$CODE"
rmuser admin_api_t2

echo "# --- refusals and plan"
post plan '{"version":"8.1","source":"sury"}'; r=$R; check "plan 8.1 refused" 400 "$CODE"; checkg "plan 8.1 message" "*CloudPanel itself*" "$r"
post switch '{"version":"8.4","source":"sury"}'; r=$R; check "switch 8.4 refused" 400 "$CODE"
post rollback '{"version":"8.1"}'; r=$R; check "rollback 8.1 refused" 400 "$CODE"
post switch '{"version":"8.3; rm -rf /","source":"sury"}'; r=$R; check "switch injection refused" 400 "$CODE"
post switch '{"version":"8.3","source":"nonsense"}'; r=$R; check "switch unknown source refused" 400 "$CODE"
post plan '{"version":"8.3","source":"sury"}'; r=$R; check "plan 8.3 sury HTTP" 200 "$CODE"
check "plan is a dry run, ok" "true true" "$(echo "$r" | jget data.ok) $(echo "$r" | jget data.dry_run)"
checkg "plan lists php8.3-fpm" '*php8.3-fpm*' "$(echo "$r" | jget data.install)"
check "plan changed nothing (still cloudpanel)" cloudpanel "$(clp-phpctl status --json | python3 -c 'import sys,json; print([v for v in json.load(sys.stdin)["versions"] if v["version"]=="8.3"][0]["source"])')"

wait_job() { # id -> final status (polls the API like the page does)
  local id=$1 i st
  for i in $(seq 1 400); do
    st=$(curl -sk -b $J "$PANEL/phpctl/api/job/$id" | jget data.status); [ "$st" != running ] && break; sleep 2
  done; echo "$st"; }

echo "# --- real switch 8.3 -> sury (two simultaneous requests: exactly one may start)"
( post switch '{"version":"8.3","source":"sury"}'; echo "$R" > /tmp/sw1.json; echo "$CODE" > /tmp/sw1.code ) &
( sleep 0.05; TOKB=$TOK; curl -sk -b $J -o /tmp/sw2.json -w '%{http_code}' -X POST -H "Origin: $ORIGIN" -H 'Content-Type: application/json' -H "X-CSRF-Token: $TOKB" -d '{"version":"8.2","source":"sury"}' $PANEL/phpctl/api/switch > /tmp/sw2.code ) &
wait
check "two simultaneous switches: statuses" "200 409" "$(sort <(cat /tmp/sw1.code) <(cat /tmp/sw2.code) | tr '\n' ' ' | sed 's/ $//')"
if [ "$(cat /tmp/sw1.code)" = 200 ]; then JOB=$(jget data.job < /tmp/sw1.json); LOSER=/tmp/sw2.json; else JOB=$(jget data.job < /tmp/sw2.json); LOSER=/tmp/sw1.json; fi
check "loser got busy error" busy "$(jget error < $LOSER)"
check "job id format (32 hex)" 1 "$(echo "$JOB" | grep -cE '^[0-9a-f]{32}$')"
post switch '{"version":"8.0","source":"sury"}'; r=$R; check "third switch while running" "409 busy" "$CODE $(echo "$r" | jget error)"
post plan '{"version":"8.2","source":"distro"}'; r=$R; check "plan while a job runs" "409 busy" "$CODE $(echo "$r" | jget error)"
post rollback '{"version":"8.3"}'; r=$R; check "rollback while a job runs" "409 busy" "$CODE $(echo "$r" | jget error)"
sleep 3; r=$(curl -sk -b $J "$PANEL/phpctl/api/job/$JOB"); check "job reports running with partial log" "running" "$(echo "$r" | jget data.status)"
echo "    partial log (first line): $(echo "$r" | jget data.log | head -1 | cut -c1-100)"
st=$(wait_job "$JOB"); check "switch job final status" ok "$st"
r=$(curl -sk -b $J "$PANEL/phpctl/api/job/$JOB"); check "job exit code" 0 "$(echo "$r" | jget data.exit_code)"
checkg "job log shows the result line" "*php8.3 now uses sury*" "$(echo "$r" | jget data.log)"
check "status via API now says sury" sury "$(curl -sk -b $J $PANEL/phpctl/api/status | python3 -c 'import sys,json; print([v for v in json.load(sys.stdin)["data"]["versions"] if v["version"]=="8.3"][0]["source"])')"
checkg "test site answers on 8.3 (sury, 59 ext)" "*PHPVER=8.3*EXTENSIONS=59*" "$(site)"
check "clp-phpctl doctor after switch" 0 "$(clp-phpctl doctor >/dev/null 2>&1; echo $?)"
check "panel login still 200" 200 "$(req none /login)"

echo "# --- rollback 8.3 via API"
post rollback '{"version":"8.3"}'; r=$R; check "rollback HTTP" 200 "$CODE"
st=$(wait_job "$(echo "$r" | jget data.job)"); check "rollback job final status" ok "$st"
check "8.3 back on cloudpanel" cloudpanel "$(clp-phpctl status --json | python3 -c 'import sys,json; print([v for v in json.load(sys.stdin)["versions"] if v["version"]=="8.3"][0]["source"])')"
checkg "test site answers on 8.3 (cloudpanel, 57 ext)" "*PHPVER=8.3*EXTENSIONS=57*" "$(site)"
check "clp-phpctl doctor after rollback" 0 "$(clp-phpctl doctor >/dev/null 2>&1; echo $?)"
post rollback '{"version":"8.3"}'; r=$R; st=$(wait_job "$(echo "$r" | jget data.job)"); check "second rollback (nothing saved): job fails cleanly" failed "$st"
r=$(curl -sk -b $J "$PANEL/phpctl/api/jobs"); checkg "jobs list has entries" "*ok*" "$(echo "$r" | jget data.jobs)"

echo "# --- audit log (last lines)"
tail -n 4 /var/log/clp-phpctl-helper.log | cut -c1-200
check "audit log mode" 600 "$(stat -c %a /var/log/clp-phpctl-helper.log)"
check "audit log records the web user uid" 1 "$(grep -c "\"peer_uid\": $(id -u clp-phpctl)" /var/log/clp-phpctl-helper.log | awk '{print ($1>0)}')"
rmuser $U
summary
