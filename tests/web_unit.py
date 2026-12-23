#!/usr/bin/env python3
"""Hostile-input tests for the helper validators, the helper socket, the web service and the CSRF code.
Run inside the clp-test container as root (after install-web.sh): python3 tests/web_unit.py"""
import hashlib, hmac, importlib.util, json, os, re, socket, subprocess, sys, time

SRC = os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "src")
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, os.path.join(SRC, path)); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m
H = load("helper", "helper/clp-phpctl-helper.py")
W = load("web", "web/clp-phpctl-web.py")
SECRET = open("/etc/clp-phpctl/web.secret", "rb").read().strip()
passed = failed = 0
def check(name, exp, act):
    global passed, failed
    ok = exp == act
    passed += ok; failed += (not ok)
    print("%s | %s | %s | %s" % ("PASS" if ok else "FAIL", name, exp, str(act)[:110]))

def herr(fn, *a):
    try: fn(*a); return "accepted"
    except H.HErr as e: return e.code

# ---- helper validators
bad_versions = ["8.3; rm -rf /", "../", "../../etc", "8.3\n", " 8.3", "8.3 ", "8.3\x00", "8", "8.", ".3", "8.3.1", "8,3", "8.3$(id)", "`id`", "８.３", "8.3|cat", "99999999.1", "-8.3", "", None, 8.3, ["8.3"], {"v": 1}, True]
for v in bad_versions:
    check("helper check_version(%r)" % (v,), "rejected", "rejected" if herr(H.check_version, v) != "accepted" else "ACCEPTED")
check("helper check_version('8.3') installed", "accepted", herr(H.check_version, "8.3"))
check("helper check_version('7.0') not installed", "unknown_version", herr(H.check_version, "7.0"))
for v in ("8.1", "8.4"):
    check("helper refuses panel-critical %s" % v, "panel_critical", herr(H.check_mutable_version, v))
for s in ["sury; id", "SURY", "Sury", "", "cloudpanel\n", "distro ", "../sury", "apt", None, 1, ["sury"]]:
    check("helper check_source(%r)" % (s,), "rejected", "rejected" if herr(H.check_source, s) != "accepted" else "ACCEPTED")
for s in H.SOURCES:
    check("helper check_source(%s)" % s, "accepted", herr(H.check_source, s))
for j in ["", "../../etc/passwd", "A" * 32, "a" * 31, "a" * 33, "g" * 32, "0123456789abcdef0123456789abcdef\n", "0123456789abcdef0123456789abcde/", None, 123, "0123456789abcdef-0123456789abcdef"]:
    check("helper check_jobid(%r)" % (j,), "rejected", "rejected" if herr(H.check_jobid, j) != "accepted" else "ACCEPTED")
check("helper check_jobid(valid hex)", "accepted", herr(H.check_jobid, "0123456789abcdef0123456789abcdef"))
for r in ["str", ["status"], None, 5, {}, {"action": "exec", "args": {}}, {"action": "status", "args": []}, {"action": "status", "args": {"x": 1}},
          {"action": "plan", "args": {"version": "8.3"}}, {"action": "plan", "args": {"version": "8.2", "source": "sury", "extra": "--i-know-the-panel-depends-on-this"}},
          {"action": "switch", "args": {"version": "8.1", "source": "sury"}}, {"action": "rollback", "args": {"version": "8.4"}},
          {"action": "job", "args": {"id": "x"}}, {"action": ["status"], "args": {}}, {"action": "STATUS", "args": {}}, {"action": "status; id", "args": {}}]:
    check("helper handle(%s)" % json.dumps(r)[:70], "rejected", "rejected" if herr(H.handle, r) != "accepted" else "ACCEPTED")
check("helper accepts only argv lists (no shell)", "False", str("shell=True" in open(os.path.join(SRC, "helper/clp-phpctl-helper.py")).read()))

# ---- helper socket, raw
def helper_raw(payload, wait=True):
    s = socket.socket(socket.AF_UNIX); s.settimeout(10); s.connect("/run/clp-phpctl/helper.sock"); s.sendall(payload)
    if not wait: s.close(); return None
    buf = b""
    try:
        while b"\n" not in buf:
            d = s.recv(65536)
            if not d: break
            buf += d
    except socket.timeout: pass
    s.close()
    try: return json.loads(buf.decode())
    except Exception: return {"raw": buf[:80].decode("latin1")}
r = helper_raw(b"{not json\n"); check("helper malformed JSON", "bad_json", r.get("error"))
r = helper_raw(b"\xff\xfe\x00garbage\n"); check("helper binary garbage", "bad_json", r.get("error"))
r = helper_raw(b"A" * 5000 + b"\n"); check("helper 5000-byte request", "too_large", r.get("error"))
r = helper_raw(b'{"action":"plan","args":{"version":"8.3; rm -rf /","source":"sury"}}\n'); check("helper plan shell-injection version", "bad_version", r.get("error"))
r = helper_raw(b'{"action":"plan","args":{"version":"8.1","source":"sury"}}\n'); check("helper plan 8.1", "panel_critical", r.get("error"))
r = helper_raw(b'{"action":"switch","args":{"version":"8.4","source":"sury"}}\n'); check("helper switch 8.4", "panel_critical", r.get("error"))
r = helper_raw(b'{"action":"job","args":{"id":"../../etc/passwd"}}\n'); check("helper job traversal id", "bad_job_id", r.get("error"))
r = helper_raw(b'{"action":"job","args":{"id":"%s"}}\n' % (b"0" * 32)); check("helper job unknown id", "not_found", r.get("error"))
helper_raw(b'{"action":"status"', wait=False)
r = helper_raw(b'{"action":"jobs","args":{}}\n'); check("helper still alive after half request", True, r.get("ok"))

# ---- socket permissions: nobody and clp must not reach the helper; only clp may reach web.sock (nginx workers)
def as_user(user, path):
    code = "import socket,sys\ns=socket.socket(socket.AF_UNIX)\ntry:\n s.connect(sys.argv[1]);print('connected')\nexcept Exception as e:\n print(type(e).__name__)"
    return subprocess.run(["runuser", "-u", user, "--", "python3", "-c", code, path], capture_output=True, text=True).stdout.strip()
check("nobody -> helper.sock", "PermissionError", as_user("nobody", "/run/clp-phpctl/helper.sock"))
check("clp (panel user) -> helper.sock", "PermissionError", as_user("clp", "/run/clp-phpctl/helper.sock"))
check("nobody -> web.sock", "PermissionError", as_user("nobody", "/run/clp-phpctl/web.sock"))
check("clp (nginx worker user) -> web.sock", "connected", as_user("clp", "/run/clp-phpctl/web.sock"))
st = os.stat("/run/clp-phpctl/helper.sock"); check("helper.sock mode", "0o660", oct(st.st_mode & 0o777))
import grp, pwd
check("helper.sock owner:group", "root:clp-phpctl", "%s:%s" % (pwd.getpwuid(st.st_uid).pw_name, grp.getgrgid(st.st_gid).gr_name))
st = os.stat("/run/clp-phpctl/web.sock"); check("web.sock owner:group:mode", "clp-phpctl:clp:0o660", "%s:%s:%s" % (pwd.getpwuid(st.st_uid).pw_name, grp.getgrgid(st.st_gid).gr_name, oct(st.st_mode & 0o777)))
r = subprocess.run(["runuser", "-u", "clp-phpctl", "--", "sudo", "-n", "true"], capture_output=True, text=True); check("clp-phpctl user has no sudo", True, r.returncode != 0)
check("clp-phpctl user shell", "/usr/sbin/nologin", pwd.getpwnam("clp-phpctl").pw_shell)
check("clp-phpctl groups", "['clp-phpctl']", str([g.gr_name for g in grp.getgrall() if "clp-phpctl" in g.gr_mem] + [grp.getgrgid(pwd.getpwnam("clp-phpctl").pw_gid).gr_name]).replace("'clp-phpctl', 'clp-phpctl'", "'clp-phpctl'"))
st = os.stat("/etc/clp-phpctl/web.secret"); check("web.secret mode/owner", "0o640 root:clp-phpctl", "%s %s:%s" % (oct(st.st_mode & 0o777), pwd.getpwuid(st.st_uid).pw_name, grp.getgrgid(st.st_gid).gr_name))
r = subprocess.run(["runuser", "-u", "nobody", "--", "cat", "/etc/clp-phpctl/web.secret"], capture_output=True, text=True); check("nobody cannot read web.secret", True, r.returncode != 0)

# ---- web service CSRF / cookie code
SID = "abcdefghij0123456789klmnop"
check("csrf deterministic", W.csrf_token(SECRET, SID), hmac.new(SECRET, SID.encode(), hashlib.sha256).hexdigest())
check("csrf differs per session", True, W.csrf_token(SECRET, SID) != W.csrf_token(SECRET, SID[::-1]))
check("csrf differs per secret", True, W.csrf_token(SECRET, SID) != W.csrf_token(b"x" * 48, SID))
for hdr in [None, "", "cloudpanel=", "cloudpanel=short", "cloudpanel=" + "a" * 65, "cloudpanel=ABCDEFGHIJKLMNOPQRSTUVWXYZ", "cloudpanel=%s; cloudpanel=%s" % (SID, SID),
            "x=1", "cloudpanel=../../../../etc/passwd", "cloudpanel=%s\n" % SID, "cloudpanel =%s" % SID]:
    check("cookie parse rejects %r" % (hdr,), None, W.parse_cookie(hdr))
check("cookie parse accepts a good one among others", SID, W.parse_cookie("a=1; cloudpanel=%s; b=2" % SID))
for b, exp in [({"version": "8.3; rm -rf /", "source": "sury"}, "invalid version"), ({"version": "8.1", "source": "sury"}, "cannot be switched"), ({"version": "8.4", "source": "sury"}, "cannot be switched"),
               ({"version": "8.3", "source": "sury; id"}, "invalid source"), ({"version": "8.3"}, "body must"), ({"version": "8.3", "source": "sury", "x": 1}, "body must"),
               ([], "body must"), ("x", "body must"), ({"version": 8.3, "source": "sury"}, "invalid version"), ({"version": "8.3\n", "source": "sury"}, "invalid version")]:
    a, e = W.validate_plan_args(b, True)
    check("web validate %s" % json.dumps(b)[:60], True, a is None and exp in (e or ""))
a, e = W.validate_plan_args({"version": "8.2", "source": "sury"}, True); check("web validate good body", {"version": "8.2", "source": "sury"}, a)
a, e = W.validate_plan_args({"version": "8.2"}, False); check("web validate rollback body", {"version": "8.2"}, a)
W._rl["mut"] = []; res = [W.rate_ok("mut", W.RATE_MAX) for _ in range(W.RATE_MAX + 3)]
check("rate limit: %d ok then blocked" % W.RATE_MAX, [True] * W.RATE_MAX + [False] * 3, res)

# ---- web service over its socket (raw HTTP so headers are exactly what we say)
def http(method, path, headers=None, body=b"", cl=True, raw_extra=b""):
    h = {"Host": "localhost:8443"}; h.update(headers or {})
    req = ("%s %s HTTP/1.1\r\n" % (method, path)).encode()
    for k, v in h.items(): req += ("%s: %s\r\n" % (k, v)).encode()
    if cl and body is not None and method == "POST": req += ("Content-Length: %d\r\n" % len(body)).encode()
    req += b"Connection: close\r\n\r\n" + (body or b"") + raw_extra
    s = socket.socket(socket.AF_UNIX); s.settimeout(15); s.connect("/run/clp-phpctl/web.sock")
    try: s.sendall(req)
    except OSError: pass
    buf = b""
    try:
        while True:
            d = s.recv(65536)
            if not d: break
            buf += d
    except (socket.timeout, ConnectionResetError): pass
    s.close()
    head, _, rest = buf.partition(b"\r\n\r\n")
    try: code = int(head.split()[1])
    except Exception: code = 0
    hd = {l.split(b":", 1)[0].decode().lower(): l.split(b":", 1)[1].strip().decode() for l in head.split(b"\r\n")[1:] if b":" in l}
    try: js = json.loads(rest.decode())
    except Exception: js = None
    return code, hd, js, rest
CK = {"Cookie": "cloudpanel=" + SID}
TOK = W.csrf_token(SECRET, SID)
GOOD = {"Cookie": "cloudpanel=" + SID, "Origin": "https://localhost:8443", "Content-Type": "application/json", "X-CSRF-Token": TOK}
body = json.dumps({"version": "8.3; rm -rf /", "source": "sury"}).encode()
def err(r): return (r[0], (r[2] or {}).get("error"))
check("POST without cookie", (401, "no_session"), err(http("POST", "/phpctl/api/plan", {"Origin": "https://localhost:8443", "Content-Type": "application/json"}, body)))
check("POST missing CSRF token", (403, "bad_csrf"), err(http("POST", "/phpctl/api/plan", {**GOOD, "X-CSRF-Token": ""}, body)))
h = dict(GOOD); del h["X-CSRF-Token"]
check("POST no CSRF header at all", (403, "bad_csrf"), err(http("POST", "/phpctl/api/plan", h, body)))
check("POST wrong CSRF token", (403, "bad_csrf"), err(http("POST", "/phpctl/api/plan", {**GOOD, "X-CSRF-Token": "0" * 64}, body)))
check("POST CSRF token of another session", (403, "bad_csrf"), err(http("POST", "/phpctl/api/plan", {**GOOD, "X-CSRF-Token": W.csrf_token(SECRET, "zzzzzzzzzzzzzzzzzzzzzzzzzz")}, body)))
check("POST CSRF token truncated", (403, "bad_csrf"), err(http("POST", "/phpctl/api/plan", {**GOOD, "X-CSRF-Token": TOK[:-1]}, body)))
check("POST cross-origin", (403, "bad_origin"), err(http("POST", "/phpctl/api/plan", {**GOOD, "Origin": "https://evil.example"}, body)))
check("POST origin with other port", (403, "bad_origin"), err(http("POST", "/phpctl/api/plan", {**GOOD, "Origin": "https://localhost:9999"}, body)))
h = dict(GOOD); del h["Origin"]
check("POST without Origin", (403, "bad_origin"), err(http("POST", "/phpctl/api/plan", h, body)))
check("POST Sec-Fetch-Site cross-site", (403, "bad_origin"), err(http("POST", "/phpctl/api/plan", {**GOOD, "Sec-Fetch-Site": "cross-site"}, body)))
check("POST text/plain", (415, "bad_content_type"), err(http("POST", "/phpctl/api/plan", {**GOOD, "Content-Type": "text/plain"}, body)))
check("POST form-encoded", (415, "bad_content_type"), err(http("POST", "/phpctl/api/plan", {**GOOD, "Content-Type": "application/x-www-form-urlencoded"}, b"version=8.3&source=sury")))
check("POST json with charset ok -> validation", (400, "bad_request"), err(http("POST", "/phpctl/api/plan", {**GOOD, "Content-Type": "application/json; charset=utf-8"}, body)))
check("POST 100 KB body", (413, "too_large"), err(http("POST", "/phpctl/api/plan", GOOD, b'{"version":"' + b"A" * 100000 + b'"}')))
check("POST declared 5 GB body", 413, http("POST", "/phpctl/api/plan", {**GOOD, "Content-Length": "5000000000"}, b"{}", cl=False)[0])
check("POST no Content-Length", (411, "length_required"), err(http("POST", "/phpctl/api/plan", GOOD, b"", cl=False)))
check("POST chunked", (411, "length_required"), err(http("POST", "/phpctl/api/plan", {**GOOD, "Transfer-Encoding": "chunked"}, b"", cl=False, raw_extra=b"2\r\n{}\r\n0\r\n\r\n")))
check("POST malformed JSON", (400, "bad_json"), err(http("POST", "/phpctl/api/plan", GOOD, b"{nope")))
check("POST JSON non-UTF8", (400, "bad_json"), err(http("POST", "/phpctl/api/plan", GOOD, b'{"version":"\xff"}')))
for b, nm in [(b'{"version":"8.1","source":"sury"}', "plan 8.1"), (b'{"version":"8.4","source":"sury"}', "plan 8.4"), (b'{"version":"8.3","source":"apt"}', "unknown source"),
              (b'{"version":"../","source":"sury"}', "traversal version"), (b'[]', "array body"), (b'{"version":"8.3","source":"sury","x":1}', "extra key"), (b'"8.3"', "string body"), (b'null', "null body")]:
    check("POST /api/plan %s" % nm, (400, "bad_request"), err(http("POST", "/phpctl/api/plan", GOOD, b)))
check("POST /api/switch 8.1", (400, "bad_request"), err(http("POST", "/phpctl/api/switch", GOOD, b'{"version":"8.1","source":"sury"}')))
check("POST /api/rollback 8.4", (400, "bad_request"), err(http("POST", "/phpctl/api/rollback", GOOD, b'{"version":"8.4"}')))
check("POST /api/rollback with source key", (400, "bad_request"), err(http("POST", "/phpctl/api/rollback", GOOD, b'{"version":"8.3","source":"sury"}')))
check("POST unknown route", (404, "not_found"), err(http("POST", "/phpctl/api/doctor", GOOD, b"{}")))
check("POST /phpctl/api/csrf", (404, "not_found"), err(http("POST", "/phpctl/api/csrf", GOOD, b"{}")))
for m in ("PUT", "DELETE", "PATCH", "OPTIONS", "HEAD"):
    check("method %s" % m, 405, http(m, "/phpctl/api/status", CK)[0])
check("GET job bad id (traversal, rejected by path filter)", (404, "not_found"), err(http("GET", "/phpctl/api/job/..%2f..%2fetc%2fpasswd", CK)))
check("GET job id with encoded slash", (400, "bad_job_id"), err(http("GET", "/phpctl/api/job/a%2fb", CK)))
check("GET job uppercase id", (400, "bad_job_id"), err(http("GET", "/phpctl/api/job/" + "A" * 32, CK)))
check("GET job id with extra segment", (404, "not_found"), err(http("GET", "/phpctl/api/job/" + "a" * 32 + "/x", CK)))
check("GET job unknown valid id", (404, "not_found"), err(http("GET", "/phpctl/api/job/" + "0" * 32, CK)))
check("GET api without cookie", (401, "no_session"), err(http("GET", "/phpctl/api/status")))
check("GET api with malformed cookie", (401, "no_session"), err(http("GET", "/phpctl/api/status", {"Cookie": "cloudpanel=../../x"})))
for p in ["/phpctl/../etc/passwd", "/phpctl/%2e%2e/etc/passwd", "/phpctl//etc/passwd", "/etc/passwd", "/", "/phpctl/static/../app.js", "/phpctl/app.js/../../x", "/phpctl/index.html", "/phpctl/.env", "/phpctl/clp-phpctl-web.py"]:
    check("GET %s" % p, 404, http("GET", p, CK)[0])
c, hd, _, rest = http("GET", "/phpctl/", {})
check("GET /phpctl/ (page) status", 200, c)
for k, v in [("content-security-policy", W.CSP), ("x-content-type-options", "nosniff"), ("referrer-policy", "no-referrer"), ("x-frame-options", "DENY")]:
    check("page header %s" % k, v, hd.get(k))
c, hd, _, _ = http("GET", "/phpctl/api/csrf", CK)
check("api csrf 200 + no-store", (200, "no-store"), (c, hd.get("cache-control")))
check("CSP has no 'unsafe-inline'", True, "unsafe" not in W.CSP and "script-src 'self'" in W.CSP)
page = open(os.path.join(SRC, "web/static/index.html")).read()
check("page has no inline <script> body / on* handlers / style attr", True, not any(x in page.lower() for x in (" onclick", " onload", "style=", "javascript:")) and page.lower().count("<script") == 1 and "<script src=" in page.lower())
js = open(os.path.join(SRC, "web/static/app.js")).read()
check("app.js never uses innerHTML/outerHTML/insertAdjacentHTML/document.write/eval", True, not any(x in js for x in ("innerHTML", "outerHTML", "insertAdjacentHTML", "document.write", "eval(", "new Function")))
check("app.js hides an unavailable distro target (data-driven)", True, "return s === 'distro' && !!(v.unavailable || {})[s];" in js and "if (s === v.source || hiddenSource(v, s)) return;" in js)
check("app.js hides the distro reason line too", True, "s !== v.source && !hiddenSource(v, s)" in js)
check("app.js has no empty selector (rollback kept)", True, "if (usable) { wrap.appendChild(sel); wrap.appendChild(go); }" in js and "No other source available" in js)
check("app.js has no hardcoded PHP version", None, re.search(r"['\"][78]\.\d['\"]", js))
css = open(os.path.join(SRC, "web/static/app.css")).read()
check("doctor results are in a labelled dialog with a close button", True, '<dialog id="doctor-dlg" aria-labelledby="doc-h">' in page and 'id="doctor-close"' in page and "doctor-card" not in page + js)
check("doctor dialog shows a running message and clears the old results", True, "doctorStatus('', 'Doctor is running...');" in js and "$('doctor-list').textContent = '';" in js and "$('doctor-result').textContent = '';" in js)
check("doctor dialog shows a failed request inside itself", True, "doctorStatus('error', e.message)" in js)
check("doctor dialog opens modal and returns focus on close (incl. Escape)", True, "$('doctor-dlg').addEventListener('close', doctorClosed)" in js and "d.showModal()" in js)
check("doctor dialog fits the viewport and scrolls inside", True, "max-height: calc(100dvh - 24px)" in css and ".dlg-body { flex: 1 1 auto; min-height: 0; overflow: auto;" in css)
check("page has no inline script, style or handlers (CSP)", None, re.search(r"<script(?![^>]*\bsrc=)|<style|\sstyle=|\son[a-z]+=", page))
check("page has the distro note, hidden by default", True, re.search(r'<p id="distro-note"[^>]* hidden>', page) is not None)
time.sleep(0.2)
print("passed=%d failed=%d" % (passed, failed)); sys.exit(1 if failed else 0)
