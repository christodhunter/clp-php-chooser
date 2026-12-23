#!/usr/bin/env python3
"""clp-phpctl web service: unprivileged, unix socket only, stdlib only.

Sits behind nginx auth_request (admin check) but validates everything again.
Talks to the root helper over /run/clp-phpctl/helper.sock (allowlist there too).
"""
import hashlib
import hmac
import http.server
import json
import os
import re
import socket
import socketserver
import sys
import threading
import time

BASE = "/phpctl"
STATIC_DIR = os.environ.get("CLP_PHPCTL_STATIC", os.path.join(os.path.dirname(os.path.realpath(__file__)), "static"))
SECRET_FILE = os.environ.get("CLP_PHPCTL_SECRET", "/etc/clp-phpctl/web.secret")
HELPER_SOCK = os.environ.get("CLP_PHPCTL_HELPER_SOCK", "/run/clp-phpctl/helper.sock")
LISTEN_PATH = os.environ.get("CLP_PHPCTL_LISTEN", "/run/clp-phpctl/web.sock")

MAX_BODY = 1024
COOKIE_NAME = "cloudpanel"
ACTOR_RE = re.compile(r"^[A-Za-z0-9._@+-]{1,64}\Z")
ACTOR_HEADER = "X-Phpctl-User"
COOKIE_RE = re.compile(r"^[a-z0-9,-]{20,64}\Z")
VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\Z")
JOBID_RE = re.compile(r"^[0-9a-f]{32}\Z")
SOURCES = ("cloudpanel", "sury", "distro")
PANEL_CRITICAL_FIXED = ("8.1", "8.4")
UNIT_DIRS = ("/etc/systemd/system", "/usr/lib/systemd/system", "/lib/systemd/system")
PANEL_FPM_RE = re.compile(r"php-?fpm([0-9]+\.[0-9]+)\b")
RATE_MAX, RATE_WINDOW = 10, 60.0     # mutating calls (plan/switch/rollback) per window and per session
RATE_GLOBAL = 30                      # ... and across all sessions, so one session cannot lock the others out (L7)
DOCTOR_MAX, DOCTOR_GLOBAL = 6, 18     # doctor runs per window: per session / all sessions
STATUS_MAX, STATUS_GLOBAL = 30, 90    # status polls per window (the helper also caches the result, L6)
STATIC = {"": ("index.html", "text/html; charset=utf-8"),
          "app.js": ("app.js", "application/javascript; charset=utf-8"),
          "app.css": ("app.css", "text/css; charset=utf-8")}

CSP = ("default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; "
       "base-uri 'none'; form-action 'none'; frame-ancestors 'none'")


def load_secret():
    with open(SECRET_FILE, "rb") as f:
        s = f.read().strip()
    if len(s) < 32:
        raise SystemExit("web.secret too short")
    return s


SECRET = None
_rl_lock = threading.Lock()
_rl = {}
_conn_sem = threading.BoundedSemaphore(16)


def rate_ok(kind, limit, sid=None, global_limit=None):
    """Sliding window. With sid the call counts against that session (limit) and against everybody (global_limit),
    so a single session can exhaust only its own budget."""
    now = time.monotonic()
    with _rl_lock:
        keys = [(kind, None, global_limit if global_limit is not None else limit)] if sid is None else \
               [(kind + ":" + sid, None, limit), (kind, None, global_limit or limit)]
        qs = []
        for k, _, lim in keys:
            q = [t for t in _rl.get(k, ()) if now - t < RATE_WINDOW]
            if len(q) >= lim:
                _rl[k] = q
                return False
            qs.append((k, q))
        for k, q in qs:
            q.append(now)
            _rl[k] = q
        if len(_rl) > 512:                      # forget idle sessions
            for k in [k for k, v in _rl.items() if not v or now - v[-1] >= RATE_WINDOW]:
                del _rl[k]
        return True


def panel_critical():
    """Fixed 8.1/8.4 plus every version the panel's own php-fpm unit (clp-php-fpm.service) runs (L11)."""
    out = list(PANEL_CRITICAL_FIXED)
    for d in UNIT_DIRS:
        try:
            with open(os.path.join(d, "clp-php-fpm.service")) as f:
                for line in f:
                    if line.startswith(("ExecStart=", "ExecReload=")):
                        for v in PANEL_FPM_RE.findall(line):
                            if v not in out:
                                out.append(v)
        except OSError:
            continue
    return tuple(out)


def parse_cookie(header):
    """Return the panel session id, or None. Rejects duplicates and malformed values."""
    if not header or len(header) > 4096:
        return None
    vals = []
    for part in header.split(";"):
        k, _, v = part.lstrip(" ").partition("=")
        if k == COOKIE_NAME:
            vals.append(v.rstrip(" "))
    if len(vals) != 1 or not COOKIE_RE.match(vals[0]):
        return None
    return vals[0]


def csrf_token(secret, sid):
    return hmac.new(secret, sid.encode(), hashlib.sha256).hexdigest()


def clean_actor(value):
    """Audit name from the X-Phpctl-User header that nginx sets from the auth subrequest (the client's own value
    is overwritten there). Data only, never used for authorization; anything odd becomes "unknown"."""
    if isinstance(value, str) and ACTOR_RE.match(value):
        return value
    return "unknown"


def helper_call(action, args=None, actor="unknown"):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(900)
    try:
        s.connect(HELPER_SOCK)
        s.sendall((json.dumps({"action": action, "args": args or {}, "actor": actor}) + "\n").encode())
        buf = b""
        while b"\n" not in buf:
            d = s.recv(65536)
            if not d:
                break
            buf += d
            if len(buf) > 2_000_000:
                break
        return json.loads(buf.split(b"\n", 1)[0].decode("utf-8"))
    except (OSError, ValueError):
        return {"ok": False, "error": "helper_unavailable", "message": "root helper is not reachable"}
    finally:
        s.close()


def validate_plan_args(body, need_source):
    keys = {"version", "source"} if need_source else {"version"}
    if not isinstance(body, dict) or set(body) != keys:
        return None, "body must contain exactly: " + ", ".join(sorted(keys))
    v = body["version"]
    if not isinstance(v, str) or len(v) > 8 or not VERSION_RE.match(v):
        return None, "invalid version"
    if v in panel_critical():
        return None, "PHP %s is used by CloudPanel itself and cannot be switched here" % v
    out = {"version": v}
    if need_source:
        s = body["source"]
        if not isinstance(s, str) or s not in SOURCES:
            return None, "invalid source"
        out["source"] = s
    return out, None


ERR_STATUS = {"busy": 409, "bad_version": 400, "bad_source": 400, "unknown_version": 404, "panel_critical": 403,
              "bad_job_id": 400, "not_found": 404, "bad_request": 400, "forbidden": 502,
              "helper_unavailable": 503, "timeout": 504}


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "clp-phpctl"
    sys_version = ""
    protocol_version = "HTTP/1.1"
    timeout = 20

    def address_string(self):
        return "unix"

    def log_message(self, fmt, *a):
        sys.stderr.write("%s %s actor=%s\n" % (self.command, self.path.split("?")[0][:100], self._actor()))

    # --- output
    def _headers(self, status, ctype, length, api):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(length))
        self.send_header("Content-Security-Policy", CSP)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Permissions-Policy", "geolocation=(), camera=(), microphone=()")
        self.send_header("Cache-Control", "no-store" if api else "no-cache")
        self.end_headers()

    def _json(self, status, obj):
        data = json.dumps(obj).encode()
        self._headers(status, "application/json; charset=utf-8", len(data), True)
        if self.command != "HEAD":
            self.wfile.write(data)

    def _err(self, status, code, msg):
        self._json(status, {"ok": False, "error": code, "message": msg})

    def _from_helper(self, resp):
        if resp.get("ok"):
            self._json(200, {"ok": True, "data": resp.get("data")})
        else:
            code = str(resp.get("error", "error"))
            self._err(ERR_STATUS.get(code, 500), code, str(resp.get("message", ""))[:300])

    # --- routing
    def _route(self):
        p = self.path.split("?", 1)[0]
        if "\x00" in p or ".." in p or "//" in p:
            return None
        if p == BASE:
            p = BASE + "/"
        if not p.startswith(BASE + "/"):
            return None
        return p[len(BASE) + 1:]

    def _actor(self):
        return clean_actor(self.headers.get(ACTOR_HEADER))

    def _session(self):
        return parse_cookie(self.headers.get("Cookie"))

    def do_GET(self):
        rel = self._route()
        if rel is None:
            return self._err(404, "not_found", "not found")
        if rel in STATIC:
            fn, ctype = STATIC[rel]
            try:
                with open(os.path.join(STATIC_DIR, fn), "rb") as f:
                    data = f.read()
            except OSError:
                return self._err(404, "not_found", "not found")
            self._headers(200, ctype, len(data), False)
            self.wfile.write(data)
            return
        if not rel.startswith("api/"):
            return self._err(404, "not_found", "not found")
        sid = self._session()
        if sid is None:
            return self._err(401, "no_session", "missing or malformed panel session cookie")
        if rel == "api/csrf":
            return self._json(200, {"ok": True, "data": {"token": csrf_token(SECRET, sid)}})
        if rel == "api/status":
            if not rate_ok("sta", STATUS_MAX, sid, STATUS_GLOBAL):
                return self._err(429, "rate_limited", "too many requests")
            return self._from_helper(helper_call("status", actor=self._actor()))
        if rel == "api/doctor":
            if not rate_ok("doc", DOCTOR_MAX, sid, DOCTOR_GLOBAL):
                return self._err(429, "rate_limited", "too many requests")
            return self._from_helper(helper_call("doctor", actor=self._actor()))
        if rel == "api/jobs":
            return self._from_helper(helper_call("jobs", actor=self._actor()))
        m = re.match(r"^api/job/([^/]*)\Z", rel)
        if m:
            if not JOBID_RE.match(m.group(1)):
                return self._err(400, "bad_job_id", "job id must be 32 hex characters")
            return self._from_helper(helper_call("job", {"id": m.group(1)}, actor=self._actor()))
        return self._err(404, "not_found", "not found")

    def do_POST(self):
        rel = self._route()
        if rel not in ("api/plan", "api/switch", "api/rollback"):
            return self._err(404, "not_found", "not found")
        # body is validated before it is read: size, type, origin, token
        sid = self._session()
        if sid is None:
            return self._err(401, "no_session", "missing or malformed panel session cookie")
        host = self.headers.get("Host", "")
        origin = self.headers.get("Origin", "")
        m = re.match(r"^https?://([^/]+)\Z", origin)
        if not m or not host or m.group(1).lower() != host.lower():
            self.close_connection = True
            return self._err(403, "bad_origin", "Origin must match Host")
        sfs = self.headers.get("Sec-Fetch-Site")
        if sfs is not None and sfs != "same-origin":
            self.close_connection = True
            return self._err(403, "bad_origin", "cross-site request refused")
        ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        if ctype != "application/json":
            self.close_connection = True
            return self._err(415, "bad_content_type", "Content-Type must be application/json")
        tok = self.headers.get("X-CSRF-Token", "")
        if not tok or not hmac.compare_digest(tok.encode("utf-8", "replace"), csrf_token(SECRET, sid).encode()):
            self.close_connection = True
            return self._err(403, "bad_csrf", "missing or invalid CSRF token")
        if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            self.close_connection = True
            return self._err(411, "length_required", "Content-Length required")
        try:
            n = int(self.headers.get("Content-Length", ""))
        except ValueError:
            self.close_connection = True
            return self._err(411, "length_required", "Content-Length required")
        if n < 0 or n > MAX_BODY:
            self.close_connection = True
            return self._err(413, "too_large", "body too large")
        raw = self.rfile.read(n)
        try:
            body = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return self._err(400, "bad_json", "malformed JSON")
        args, err = validate_plan_args(body, rel != "api/rollback")
        if err:
            return self._err(400, "bad_request", err)
        if not rate_ok("mut", RATE_MAX, sid, RATE_GLOBAL):
            return self._err(429, "rate_limited", "too many requests")
        action = {"api/plan": "plan", "api/switch": "switch", "api/rollback": "rollback"}[rel]
        return self._from_helper(helper_call(action, args, actor=self._actor()))

    def _no(self):
        self.close_connection = True
        self._err(405, "method_not_allowed", "method not allowed")

    do_PUT = do_DELETE = do_PATCH = do_OPTIONS = do_HEAD = _no


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    request_queue_size = 32

    def process_request(self, request, client_address):
        if not _conn_sem.acquire(blocking=False):
            try:
                request.close()
            finally:
                return
        super().process_request(request, client_address)

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            _conn_sem.release()


def make_server():
    srv = Server(LISTEN_PATH, Handler, bind_and_activate=False)
    if os.environ.get("LISTEN_FDS") == "1" and os.environ.get("LISTEN_PID") == str(os.getpid()):
        srv.socket.close()
        srv.socket = socket.fromfd(3, socket.AF_UNIX, socket.SOCK_STREAM)
        srv.server_address = LISTEN_PATH
    else:
        try:
            os.unlink(LISTEN_PATH)
        except OSError:
            pass
        srv.server_bind()
        os.chmod(LISTEN_PATH, 0o660)
        srv.server_activate()
    return srv


def main():
    global SECRET
    SECRET = load_secret()
    make_server().serve_forever()


if __name__ == "__main__":
    main()
