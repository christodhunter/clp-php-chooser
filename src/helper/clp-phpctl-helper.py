#!/usr/bin/env python3
"""clp-phpctl root helper.

Socket-activated (Accept=yes): systemd hands the connected socket to us as fd 0.
One JSON request line in, one JSON response line out. Strict allowlist, argv exec only.

  --run-job <id>   internal: runs inside the systemd-run job unit (reads the job file)
"""
import fcntl
import json
import os
import pwd
import re
import signal
import socket
import struct
import stat
import subprocess
import sys
import tempfile
import time
import uuid

TESTMODE_FILE = "/etc/clp-phpctl/test-mode"


def test_mode():
    """Test hooks and environment overrides only count while the root-owned marker file exists (regular file, not a
    symlink, owner root, not group/other-writable; if it names a pid that process must be alive). L8."""
    try:
        st = os.lstat(TESTMODE_FILE)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != 0 or st.st_mode & 0o022:
            return False
        with open(TESTMODE_FILE) as f:
            digits = "".join(c for c in f.read(16) if c.isdigit())
    except OSError:
        return False
    if digits:
        try:
            os.kill(int(digits), 0)
        except PermissionError:
            return True
        except OSError:
            return False
    return True


def test_env(name, default):
    v = os.environ.get(name)
    return v if v and test_mode() else default


CLI = test_env("CLP_PHPCTL_BIN", "/usr/local/sbin/clp-phpctl")
JOBS = test_env("CLP_PHPCTL_JOBS", "/var/lib/clp-phpctl/jobs")
AUDIT = test_env("CLP_PHPCTL_AUDIT", "/var/log/clp-phpctl-helper.log")
LOCK_DIR = "/run/clp-phpctl-locks"       # root-only 0700; the unprivileged web service never needs it
CLI_LOCK = test_env("CLP_PHPCTL_LOCK", LOCK_DIR + "/clp-phpctl.lock")
PHP_ETC = test_env("CLP_PHPCTL_PHP_ETC", "/etc/php")
SPAWN_LOCK = LOCK_DIR + "/spawn.lock"
STATUS_LOCK = LOCK_DIR + "/status.lock"
STATUS_CACHE = LOCK_DIR + "/status.cache"   # root-only directory; result of the last `status` run (L6)
CONF = test_env("CLP_PHPCTL_HELPER_CONF", "/etc/clp-phpctl/helper.conf")
WEB_USER = "clp-phpctl"

VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\Z")
JOBID_RE = re.compile(r"^[0-9a-f]{32}\Z")
ACTOR_RE = re.compile(r"^[A-Za-z0-9._@+-]{1,64}\Z")
ACTOR_FULL_RE = re.compile(r"^(panel|unix):[A-Za-z0-9._@+-]{1,64}\Z")
SOURCES = ("cloudpanel", "sury", "distro")
PANEL_CRITICAL_FIXED = ("8.1", "8.4")
UNIT_DIRS = ("/etc/systemd/system", "/usr/lib/systemd/system", "/lib/systemd/system")
PANEL_FPM_RE = re.compile(r"php-?fpm([0-9]+\.[0-9]+)\b")
JOB_START_GRACE = 15      # seconds after start_job during which a not-yet-active unit is not "vanished" (L3)
MAX_REQ = 2048
MAX_LOG = 262144          # job log cap (bytes)
RETURN_LOG = 65536        # tail returned to the client
KEEP_JOBS = 50

ACTIONS = {
    "status": (),
    "doctor": (),
    "plan": ("version", "source"),
    "switch": ("version", "source"),
    "rollback": ("version",),
    "job": ("id",),
    "jobs": (),
}


class HErr(Exception):
    def __init__(self, code, msg):
        super().__init__(msg)
        self.code = code
        self.msg = msg


def conf_int(key, default, lo, hi):
    """key=value lines in /etc/clp-phpctl/helper.conf (root-owned); falls back to the constant."""
    try:
        with open(CONF) as f:
            for line in f:
                k, _, v = line.strip().partition("=")
                if k.strip() == key and v.strip().isdigit():
                    return max(lo, min(hi, int(v.strip())))
    except OSError:
        pass
    return default


def conf_str(key, pattern):
    try:
        with open(CONF) as f:
            for line in f:
                k, _, v = line.strip().partition("=")
                if k.strip() == key and re.match(pattern, v.strip()):
                    return v.strip()
    except OSError:
        pass
    return None


def secure_lock_dir():
    """Lock files only live in a root-owned 0700 directory (an unprivileged user must not flock them)."""
    old = os.umask(0o077)
    try:
        os.makedirs(LOCK_DIR, mode=0o700, exist_ok=True)
        os.chown(LOCK_DIR, 0, 0)
        os.chmod(LOCK_DIR, 0o700)
    finally:
        os.umask(old)
    for legacy in ("/run/clp-phpctl.lock", "/run/clp-phpctl-patcher.lock", "/run/clp-phpctl-spawn.lock"):
        try:
            os.unlink(legacy)
        except OSError:
            pass


def open_lock(path):
    secure_lock_dir() if os.path.dirname(path) == LOCK_DIR else None
    fd = os.open(path, os.O_WRONLY | os.O_CREAT, 0o600)
    try:
        os.fchown(fd, 0, 0)
        os.fchmod(fd, 0o600)
    except OSError:
        pass
    return fd


def audit(peer, action, args, result, actor="unknown", job=None):
    """One JSON line per request: who (actor = panel admin name as forwarded by the web service, data only),
    what (action + version/source), which job, and the outcome. No secrets are ever in a request."""
    try:
        rec = {"ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "actor": actor, "peer_uid": peer[0], "peer_pid": peer[1],
               "action": action, "args": args, "job": job, "result": result}
        line = json.dumps(rec, ensure_ascii=True)[:1500]
        fd = os.open(AUDIT, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        with os.fdopen(fd, "a") as f:
            f.write(line + "\n")
    except OSError:
        pass


def allowed_peer(uid):
    if uid == 0:
        return True
    try:
        return uid == pwd.getpwnam(WEB_USER).pw_uid
    except KeyError:
        return False


def panel_critical():
    """Fixed 8.1/8.4 plus every version the panel's own php-fpm unit (clp-php-fpm.service) runs (L11).
    Only ever adds to the fixed list."""
    out = list(PANEL_CRITICAL_FIXED)
    dirs = test_env("CLP_PHPCTL_UNIT_DIRS", None)
    for d in (dirs.split() if dirs else UNIT_DIRS):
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


def check_version(v):
    if not isinstance(v, str) or len(v) > 8 or not VERSION_RE.match(v):
        raise HErr("bad_version", "version must look like 8.3")
    if not os.path.isdir(os.path.join(PHP_ETC, v)):
        raise HErr("unknown_version", "PHP %s is not installed" % v)
    return v


def check_mutable_version(v):
    check_version(v)
    if v in panel_critical():
        raise HErr("panel_critical", "PHP %s is used by CloudPanel itself and cannot be switched here" % v)
    return v


def check_source(s):
    if not isinstance(s, str) or s not in SOURCES:
        raise HErr("bad_source", "source must be one of cloudpanel, sury, distro")
    return s


def check_jobid(i):
    if not isinstance(i, str) or not JOBID_RE.match(i):
        raise HErr("bad_job_id", "job id must be 32 hex characters")
    return i


def actor_name(req, peer):
    """Audit identity of a request. The web service (uid clp-phpctl) forwards the admin name it got from nginx;
    it is validated again here and is attribution data only, never used for any decision."""
    a = req.get("actor") if isinstance(req, dict) else None
    if isinstance(a, str) and ACTOR_RE.match(a):
        return "panel:" + a
    if a is None and peer[0] == 0:
        return "unix:root"          # a root caller (CLI tools, tests) that names nobody
    return "panel:unknown"          # missing from the web service, or present but malformed


def cli_env(actor=None, job=None):
    env = {"PATH": "/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin", "LANG": "C.UTF-8", "HOME": "/root"}
    if actor:
        env["CLP_PHPCTL_ACTOR"] = actor
    if job:
        env["CLP_PHPCTL_JOB"] = job
    hook = conf_str("test_pause_after", r"^[a-z_]{1,24}\Z") if test_mode() else None   # test hook: needs the test-mode marker
    if hook:
        env["CLP_PHPCTL_TEST_PAUSE_AFTER"] = hook
    return env


def kill_group(p, grace=20):
    """SIGTERM the whole process group (CLI traps it and rolls back), SIGKILL after the grace period."""
    for sig, wait in ((signal.SIGTERM, grace), (signal.SIGKILL, 5)):
        try:
            os.killpg(p.pid, sig)
        except OSError:
            return
        try:
            p.wait(timeout=wait)
            return
        except subprocess.TimeoutExpired:
            continue


def run_cli(args, timeout, actor=None, job=None):
    """Run the CLI with an argv array in its own process group; return (rc, stdout, stderr).
    On timeout the whole group gets SIGTERM (the CLI's trap rolls back), then SIGKILL, then `recover` runs."""
    p = subprocess.Popen([CLI] + args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         env=cli_env(actor, job), start_new_session=True)
    try:
        out, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        kill_group(p)
        try:
            p.communicate(timeout=5)
        except Exception:
            pass
        try:
            subprocess.run([CLI, "recover", "--json"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, env=cli_env(), timeout=900)
        except Exception:
            pass
        raise HErr("timeout", "clp-phpctl did not finish in %ds and was stopped" % timeout)
    return p.returncode, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")


def status_cache_drop():
    try:
        os.unlink(STATUS_CACHE)
    except OSError:
        pass


def status_cached(actor):
    """`status` runs apt-get -s upgrade and php -m per version as root. Concurrent and repeated calls share one run:
    the calls queue on a lock, and a result younger than status_cache_sec (default 10, 0 = off) is served from the
    root-only cache file. Mutations drop the cache (L6)."""
    ttl = conf_int("status_cache_sec", 10, 0, 300)
    lockfd = open_lock(STATUS_LOCK)
    try:
        fcntl.flock(lockfd, fcntl.LOCK_EX)
        if ttl:
            try:
                st = os.stat(STATUS_CACHE)
                if 0 <= time.time() - st.st_mtime < ttl and st.st_uid == 0:
                    with open(STATUS_CACHE) as f:
                        doc = json.load(f)
                    if isinstance(doc, dict):
                        doc["_cached"] = True
                        return doc
            except (OSError, ValueError):
                pass
        t0 = time.time()
        doc = cli_json(["status", "--json"], 120, (0,), actor)
        # never cache a result computed while a job ran or ended (it could already be stale)
        busy = any(j.get("status") == "running" or (j.get("ended") or 0) >= t0 for j in list_jobs())
        if ttl and doc.get("_exit_code") == 0 and not busy:
            try:
                fd, tmp = tempfile.mkstemp(prefix="status.", suffix=".tmp", dir=LOCK_DIR)
                with os.fdopen(fd, "w") as f:
                    json.dump(doc, f)
                os.replace(tmp, STATUS_CACHE)
            except OSError:
                pass
        return doc
    finally:
        os.close(lockfd)


def cli_json(args, timeout, ok_codes, actor=None):
    rc, out, err = run_cli(args, timeout, actor)
    if rc == 5:
        raise HErr("busy", "another clp-phpctl command holds the lock")
    try:
        doc = json.loads(out)
    except ValueError:
        raise HErr("cli_error", "clp-phpctl exit %d: %s" % (rc, (err or out)[:300]))
    if rc not in ok_codes and not isinstance(doc, dict):
        raise HErr("cli_error", "clp-phpctl exit %d" % rc)
    doc["_exit_code"] = rc
    return doc


# ---- jobs ------------------------------------------------------------------
def job_path(i, ext="json"):
    return os.path.join(JOBS, "%s.%s" % (i, ext))


def write_job(job):
    # unique temp name per writer (start_job, run_job and view_job may write the same job concurrently); mkstemp is 0600
    fd, tmp = tempfile.mkstemp(prefix=job["id"] + ".", suffix=".tmp", dir=JOBS)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(job, f)
        os.replace(tmp, job_path(job["id"]))
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def read_job(i):
    try:
        with open(job_path(i)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def unit_active(i):
    r = subprocess.run(["systemctl", "is-active", "--quiet", "clp-phpctl-job-%s.service" % i],
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return r.returncode == 0


def tail_log(i, limit=RETURN_LOG):
    try:
        with open(job_path(i, "log"), "rb") as f:
            f.seek(0, 2)
            size = f.tell()
            f.seek(max(0, size - limit))
            return f.read().decode("utf-8", "replace")
    except OSError:
        return ""


def view_job(job, with_log):
    started = job.get("started")
    young = isinstance(started, (int, float)) and time.time() - started < JOB_START_GRACE
    if job.get("status") == "running" and not young and not unit_active(job["id"]):
        # runner died without writing the final state (not just "systemd-run --no-block has not started it yet":
        # young jobs are left alone, L3); re-read once to avoid racing its last write
        time.sleep(0.3)
        fresh = read_job(job["id"]) or job
        if fresh.get("status") == "running":
            fresh.update(status="failed", exit_code=-1, ended=time.time(), note="job runner vanished")
            write_job(fresh)
        job = fresh
    out = {k: job.get(k) for k in ("id", "action", "version", "source", "status", "exit_code", "started", "ended", "note")}
    if with_log:
        out["log"] = tail_log(job["id"])
    return out


def list_jobs():
    items = []
    try:
        names = [n for n in os.listdir(JOBS) if n.endswith(".json") and JOBID_RE.match(n[:-5])]
    except OSError:
        names = []
    for n in names:
        j = read_job(n[:-5])
        if j:
            items.append(j)
    items.sort(key=lambda j: j.get("started", 0), reverse=True)
    return items


def prune_jobs():
    for j in list_jobs()[KEEP_JOBS:]:
        if j.get("status") != "running":
            for ext in ("json", "log"):
                try:
                    os.unlink(job_path(j["id"], ext))
                except OSError:
                    pass


def cli_lock_busy():
    try:
        fd = open_lock(CLI_LOCK)
    except OSError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    except OSError:
        return True
    finally:
        os.close(fd)


def start_job(action, version, source, actor="unknown"):
    os.makedirs(JOBS, mode=0o700, exist_ok=True)
    os.chmod(JOBS, 0o700)
    lockfd = open_lock(SPAWN_LOCK)
    try:
        fcntl.flock(lockfd, fcntl.LOCK_EX)
        for j in list_jobs():
            if j.get("status") == "running":
                if view_job(j, False)["status"] == "running":
                    raise HErr("busy", "job %s is still running" % j["id"])
        if cli_lock_busy():
            raise HErr("busy", "another clp-phpctl command is running")
        # an interrupted earlier switch (SIGKILL, OOM, reboot) must be recovered before anything new starts
        rc, out, err = run_cli(["recover", "--json"], 900)
        if rc == 5:
            raise HErr("busy", "another clp-phpctl command is running")
        if rc != 0:
            raise HErr("recovery_failed", "an interrupted switch could not be recovered; run clp-phpctl recover as root")
        jid = uuid.uuid4().hex
        job = {"id": jid, "action": action, "version": version, "source": source, "status": "running",
               "exit_code": None, "started": time.time(), "ended": None, "actor": actor}
        write_job(job)
        status_cache_drop()
        r = subprocess.run(["systemd-run", "--quiet", "--collect", "--no-block", "--unit", "clp-phpctl-job-" + jid,
                            "--property=KillMode=mixed", "--property=SendSIGKILL=yes",
                            "--property=RuntimeMaxSec=%d" % conf_int("job_runtime_max_sec", 1800, 5, 21600),
                            "--property=TimeoutStopSec=%d" % conf_int("job_stop_timeout_sec", 600, 5, 3600),
                            sys.executable, "-I", os.path.realpath(__file__), "--run-job", jid],
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        if r.returncode != 0:
            job.update(status="failed", exit_code=-1, ended=time.time(), note="systemd-run failed")
            write_job(job)
            raise HErr("spawn_failed", "could not start the job: " + r.stderr.decode("utf-8", "replace")[:200])
        prune_jobs()
        return jid
    finally:
        os.close(lockfd)


def run_job(jid):
    """Runs as the systemd job unit (root). Streams CLI output into the capped log."""
    check_jobid(jid)
    job = read_job(jid)
    if not job or job.get("status") != "running":
        return 1
    if job["action"] == "switch":
        argv = [CLI, "switch", check_mutable_version(job["version"]), check_source(job["source"]), "--yes"]
    elif job["action"] == "rollback":
        argv = [CLI, "rollback", check_mutable_version(job["version"]), "--yes"]
    else:
        return 1
    env = cli_env(job.get("actor") if ACTOR_FULL_RE.match(str(job.get("actor", ""))) else None, jid)
    env["DEBIAN_FRONTEND"] = "noninteractive"
    written = 0
    truncated = False
    with open(job_path(jid, "log"), "wb") as log:
        os.chmod(job_path(jid, "log"), 0o600)
        p = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)

        def forward(signum, _frame):
            # RuntimeMaxSec / systemctl stop (KillMode=mixed) signal only this process: pass it to the CLI so its
            # trap can roll back; systemd sends SIGKILL to the rest after TimeoutStopSec
            try:
                p.send_signal(signum)
            except OSError:
                pass
        for sg in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sg, forward)
        while True:
            chunk = os.read(p.stdout.fileno(), 4096)
            if not chunk:
                break
            if written < MAX_LOG:
                chunk = chunk[:MAX_LOG - written]
                log.write(chunk)
                log.flush()
                written += len(chunk)
            elif not truncated:
                truncated = True
        rc = p.wait()
        if truncated:
            log.write(b"\n[output truncated at %d bytes]\n" % MAX_LOG)
    job.update(status="ok" if rc == 0 else "failed", exit_code=rc, ended=time.time())
    if rc == 5:
        job["note"] = "another clp-phpctl command held the lock"
    write_job(job)
    status_cache_drop()
    return 0


# ---- request handling --------------------------------------------------------
def handle(req, actor="panel:unknown"):
    if not isinstance(req, dict):
        raise HErr("bad_request", "request must be a JSON object")
    action = req.get("action")
    if not isinstance(action, str) or action not in ACTIONS:
        raise HErr("bad_action", "unknown action")
    args = req.get("args", {})
    if not isinstance(args, dict):
        raise HErr("bad_request", "args must be an object")
    if set(args) - set(ACTIONS[action]) or set(ACTIONS[action]) - set(args):
        raise HErr("bad_request", "args must be exactly: " + (", ".join(ACTIONS[action]) or "none"))
    if action == "status":
        return status_cached(actor)
    if action == "doctor":
        return cli_json(["doctor", "--json"], 300, (0, 1, 2), actor)
    if action == "plan":
        v, s = check_mutable_version(args["version"]), check_source(args["source"])
        return cli_json(["switch", v, s, "--dry-run", "--json"], conf_int("plan_timeout_sec", 600, 3, 3600), (0, 1, 2), actor)
    if action == "switch":
        v, s = check_mutable_version(args["version"]), check_source(args["source"])
        return {"job": start_job("switch", v, s, actor)}
    if action == "rollback":
        return {"job": start_job("rollback", check_mutable_version(args["version"]), None, actor)}
    if action == "job":
        j = read_job(check_jobid(args["id"]))
        if not j:
            raise HErr("not_found", "no such job")
        return view_job(j, True)
    if action == "jobs":
        return {"jobs": [view_job(j, False) for j in list_jobs()[:20]]}
    raise HErr("bad_action", "unknown action")


def serve():
    sock = socket.fromfd(0, socket.AF_UNIX, socket.SOCK_STREAM)
    cred = sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
    pid, uid, _gid = struct.unpack("3i", cred)
    peer = (uid, pid)
    sock.settimeout(10)
    action, args, actor, job = None, None, "panel:unknown", None
    try:
        buf = b""
        while b"\n" not in buf and len(buf) <= MAX_REQ:
            d = sock.recv(512)
            if not d:
                break
            buf += d
        if len(buf) > MAX_REQ:
            raise HErr("too_large", "request too large")
        if not allowed_peer(uid):
            raise HErr("forbidden", "peer not allowed")
        try:
            req = json.loads(buf.split(b"\n", 1)[0].decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            raise HErr("bad_json", "malformed JSON")
        if isinstance(req, dict):
            action = req.get("action") if isinstance(req.get("action"), str) else None
            args = req.get("args") if isinstance(req.get("args"), dict) else None
        actor = actor_name(req, peer)
        sock.settimeout(900)
        data = handle(req, actor)
        resp = {"ok": True, "data": data}
        if isinstance(data, dict) and isinstance(data.get("job"), str) and JOBID_RE.match(data["job"]):
            job = data["job"]
        elif action == "job" and isinstance(args, dict) and isinstance(args.get("id"), str) and JOBID_RE.match(args["id"]):
            job = args["id"]
        result = "ok"
    except HErr as e:
        resp = {"ok": False, "error": e.code, "message": e.msg}
        result = "error:" + e.code
    except Exception as e:  # never leak internals
        resp = {"ok": False, "error": "internal", "message": "internal error"}
        result = "error:internal:%s" % type(e).__name__
    audit(peer, action, args, result, actor, job)
    try:
        sock.sendall((json.dumps(resp) + "\n").encode())
    except OSError:
        pass
    return 0


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--run-job":
        return run_job(sys.argv[2])
    return serve()


if __name__ == "__main__":
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    sys.exit(main())
