# clp-phpctl web add-on

A page at `https://<panel>:8443/phpctl/` for admins to switch PHP package sources. It drives the `clp-phpctl` CLI.

## Layers (each validates on its own)

    browser -> nginx (panel vhost, auth_request) -> web service (user clp-phpctl) -> root helper (allowlist) -> clp-phpctl
                    |
                    +-> /opt/clp-php-chooser/auth/auth.php in the panel's own PHP-FPM pool (user clp)

0. **Panel basic auth** (if enabled in CloudPanel) applies to `/phpctl/` like to every other panel URL: without the basic-auth credentials the answer is 401 (page and API). The block has no `auth_basic off`. The internal `/_phpctl_auth` subrequest does not need one either (verified with basic auth enabled in `tests/security-m1.sh`: credentials + valid admin cookie give 200). The internal location is `internal`, so it is reachable only through `auth_request` of a request that already faced the server-level `auth_basic`.
1. **nginx `auth_request`** calls `auth.php` with the browser's `cloudpanel` cookie. 200 = fully authenticated admin; 403 (every failure) is mapped to a 302 to `/login`. A 401 is never produced by `auth.php`, so the panel basic-auth 401 (missing credentials) reaches the browser unchanged.
2. **Web service** (`src/web/clp-phpctl-web.py`, stdlib, socket-activated on `/run/clp-phpctl/web.sock`, owner clp-phpctl, group clp, 0660; no TCP). Routes under `/phpctl/`: `GET /`, `app.js`, `app.css`, `GET api/status|doctor|jobs|csrf|job/<id>`, `POST api/plan|switch|rollback`. POST needs Origin == Host, `Content-Type: application/json`, `X-CSRF-Token` = HMAC-SHA256(`/etc/clp-phpctl/web.secret`, session cookie value), body <= 1 KB, strict key/value validation (8.1 and 8.4 refused; the page shows why, from `status --json` `critical_reason`), 10 mutating calls/min. Strict CSP, no inline script, `no-store` on API.
3. **Root helper** (`src/helper/clp-phpctl-helper.py`, socket-activated per connection on `/run/clp-phpctl/helper.sock`, root:clp-phpctl 0660). One JSON line in, one out. Actions: `status doctor plan switch rollback job jobs`. Version must match `^[0-9]+\.[0-9]+\Z` and exist in `/etc/php`; 8.1/8.4 refused; source in cloudpanel/sury/distro; job id 32 hex. argv exec only, never `--i-know-the-panel-depends-on-this`. Peer uid (SO_PEERCRED) must be root or clp-phpctl. Audit log: `/var/log/clp-phpctl-helper.log`.
4. **Jobs**: `switch`/`rollback` run in a transient unit `clp-phpctl-job-<id>` (systemd-run), state `/var/lib/clp-phpctl/jobs/<id>.json` + `.log` (256 KB cap). One mutating job at a time (helper spawn lock, running jobs, CLI lock `/run/clp-phpctl-locks/clp-phpctl.lock`); otherwise error `busy` (HTTP 409). Before a job starts the helper runs `clp-phpctl recover` (error `recovery_failed` if an interrupted switch cannot be recovered). The job unit has `RuntimeMaxSec` (default 1800 s), `KillMode=mixed` (SIGTERM reaches the job runner, which forwards it to the CLI so its trap rolls back) and `TimeoutStopSec` (default 600 s). `plan` runs the CLI in its own process group; after the plan timeout (600 s) the whole group gets SIGTERM, then SIGKILL, then `recover` runs. Optional `/etc/clp-phpctl/helper.conf` (root, `key=value`): `job_runtime_max_sec`, `job_stop_timeout_sec`, `plan_timeout_sec`; `status_cache_sec` (default 10; the `status` result, which runs `apt-get -s upgrade` as root, is shared by concurrent and repeated calls and dropped when a job starts or ends); `test_pause_after` is a test hook (test mode only). A job younger than 15 s is never reported as "runner vanished"; job files use unique temp names; the job runner starts with `python3 -I`.

## Audit: which admin acted (M5)

`auth.php` answers 200 with an `X-Phpctl-User: <panel user name>` response header (name must match `^[A-Za-z0-9._@+-]{1,64}$`, else `id:<n>` or none). The nginx block copies it with `auth_request_set $phpctl_user $upstream_http_x_phpctl_user;` and sends `proxy_set_header X-Phpctl-User $phpctl_user;`, which replaces whatever the browser sent (an empty value is not forwarded). The web service validates it again (anything odd becomes `unknown`), logs `METHOD path actor=...` and puts it in the helper request as the top-level `actor` field. The helper validates it a third time and writes one JSON line per request to `/var/log/clp-phpctl-helper.log`: `ts, actor ("panel:<name>", "panel:unknown" or "unix:root" for root callers that name nobody), peer_uid, peer_pid, action, args (version/source), job (job id for switch/rollback/job), result`. For switch/rollback jobs the actor and the job id are handed to the CLI (`CLP_PHPCTL_ACTOR`, `CLP_PHPCTL_JOB`), so `/var/log/clp-phpctl.log` has one matching line:

    [AUDIT] actor=panel:alice via=unix:root action=switch ver=8.3 target=sury dry_run=0 job=<id> result=ok exit=0

CLI runs by hand record `actor=unix:<user>` (the sudo user when `SUDO_USER` is set). The actor is attribution data only, never used for an authorization decision. Limit: the web socket is reachable by the `clp` user (see Known gaps), so a process running as `clp` can send any header there; the page itself (through nginx) cannot. Test: `tests/security-m5.sh` (includes a client-sent fake `X-Phpctl-User`).

## Admin check (`src/auth/auth.php`)

The cookie must match `^[a-z0-9,-]{20,64}$` (exactly one `cloudpanel` cookie). The path is built from that id only: `var/sessions/sess_<id>` (not a symlink, mtime within 24 h, <= 256 KB). The file is **not unserialized**: a small non-instantiating reader parses the PHP session format and the nested security token. It requires the token for firewall `main`, authenticated, `App\Entity\User` with `role === ROLE_ADMIN` and `status`, and the 2FA state: the panel stores `mfaAuthenticated=false` in the session after the password step and `true` after the TOTP code. A session with any other `mfaAuthenticated` value, or a user with `mfa=true` without `mfaAuthenticated=true`, is refused. Any parse problem is a 403.
Why the PHP script works: the `clp` pool has no `open_basedir` and no relevant `disable_functions`. Do not set `open_basedir` per request via `PHP_ADMIN_VALUE`: it leaked into the pool worker and broke the panel (tested).

## Files and sockets

| Path | Purpose |
|---|---|
| `/opt/clp-php-chooser/{helper,web,auth}` | code, root-owned |
| `/etc/clp-phpctl/web.secret` | CSRF secret (root:clp-phpctl 0640) |
| `/etc/systemd/system/clp-phpctl-{helper.socket,helper@.service,web.socket,web.service}` | units |
| `/run/clp-phpctl/{helper,web}.sock` | the only listeners (no TCP) |
| `/var/lib/clp-phpctl/{jobs,pristine/<cloudpanel-version>,patch-state.json}` | job state, pristine copies of the patched files, patcher state |
| `/opt/clp-php-chooser/patcher`, `/usr/local/sbin/clp-phpctl-patcher` | patcher, its lib and the two block files |
| `/etc/systemd/system/clp-phpctl-patcher.{service,path,timer}`, `/etc/apt/apt.conf.d/99clp-phpctl` | watcher and apt hook |
| `src/nginx/phpctl.block.conf` | block between `# BEGIN/# END clp-php-chooser` inserted before the panel's `try_files $uri $uri/ /index.php?$args;` (the vhost uses CRLF; the patcher keeps it) |

## Patcher and watcher (menu link + nginx block survive CloudPanel updates)

`clp-phpctl-patcher` (root, bash; `status [--json]`, `check`, `apply [--wait S]`, `remove`) maintains three marked blocks:
the nginx block in `cloudpanel.conf`, and an admin-only `<li class="admin-area">PHP Sources</li>` (wrapped in its own `is_granted('ROLE_ADMIN')`) before the `<li class="user-avatar">` line of `templates/Frontend/Partial/header.html.twig` and `templates/Admin/Partial/header.html.twig`.

- **Apply** is idempotent: strip our block, require the anchor line exactly once (CRLF-aware), insert, validate (`nginx -t` with the candidate in place; `bin/console lint:twig` as `clp` on the Twig candidate), replace atomically (temp file in the same dir + `mv`), purge `var/cache/prod/twig`, reload clp-nginx, health-check `/login` (unchanged) and `/phpctl/` (302). Any failure restores the exact previous bytes of every touched file, purges the cache again, reloads, exits 1 and sets `state=paused`.
- **Pauses** (exit 2, nothing touched, `state=paused`, reason in `patch-state.json` and `clp-phpctl doctor`): an anchor is missing or appears more than once, markers are corrupt, or nginx is already invalid before patching. The nginx block and the link depend on each other: with an unpatchable `cloudpanel.conf` no link is added (an existing dead link is removed). A Twig problem alone still applies the nginx block. It re-applies by itself once the anchor is back.
- **Defers** (exit 0, logs "deferred", changes nothing): dpkg/apt lock held, `dpkg --audit` not empty, clp-nginx or clp-php-fpm inactive, an update process (`clp-update`, cloudpanel postinst) running, app tree incomplete. The service waits up to 120 s for this to clear; the timer retries later.
- **Triggers**: `.path` unit (PathChanged on both headers, `cloudpanel.conf`, `sites-enabled`, `/home/clp/htdocs`, `app`; the update moves the whole app tree), `.timer` (2 min after boot, then 15 min after each run), and `DPkg::Post-Invoke` in `/etc/apt/apt.conf.d/99clp-phpctl` which only does `systemctl start --no-block ... || true` and always exits 0. A run that changes nothing writes no watched file, so there is no trigger loop.
- **State**: `/var/lib/clp-phpctl/patch-state.json` (state, reason, per-file pristine/patched sha256, CloudPanel version, last run); pristine copies in `/var/lib/clp-phpctl/pristine/<version>/`. A SIGKILLed run is recovered on the next run (stale temp files removed, `pending` marker finishes cache purge and reload).
- **Remove** strips only our marked blocks from the current files (never restores a stale copy) and reports whether the result equals the pristine hash.
- Log: `/var/log/clp-phpctl-patcher.log`. `clp-phpctl doctor` reports the patcher (WARN when paused/unpatched).
- File safety (L1): the candidate is built in a root-only work dir and copied into the (clp-writable) target directory with `install -T`
  under a random 96-bit temp name (an existing name is unlinked first, so a symlink planted by `clp` is never written through), then checked
  once more (regular file, sha256) right before the atomic `mv`; a swapped file stops the run with nothing changed (`paused`, "staged file was
  modified"). The Twig cache is only purged when `var/cache/prod` resolves inside the app tree. Mode and owner of the original are kept.
- The update check (L5) only counts root's own `/bin/bash /usr/bin/clp-update` and the cloudpanel package's maintainer scripts (`pgrep -u root`, anchored); another user's process cannot stall the patcher.
- Sandboxing (L9): the patcher service runs with `ProtectSystem=strict` (write access to `/home/clp`, `/var/lib/clp-phpctl`, `/var/log`, its lock directory), `NoNewPrivileges`, a trimmed capability set and syscall filter (exposure 9.6 -> 4.0 in `systemd-analyze security`); the helper@ unit gets kernel/clock/hostname protection, `RestrictNamespaces`, a trimmed capability set and `@system-service @privileged @mount` (7.9 -> 5.0; no `ProtectSystem`, because `recover` reinstalls packages).
- Test hooks, honoured only in test mode (marker `/etc/clp-phpctl/test-mode`, see README): `CLP_PATCHER_TEST_{NGINX_FAIL,RELOAD_FAIL,HEALTH_FAIL,DPKG_BUSY}=1`, `CLP_PATCHER_TEST_KILL_AT=after_temp|after_nginx_mv`.

To take the link and block away without uninstalling the add-on: `systemctl disable --now clp-phpctl-patcher.path clp-phpctl-patcher.timer; clp-phpctl-patcher remove` (the apt hook then only starts a service that re-applies, so also delete `/etc/apt/apt.conf.d/99clp-phpctl`).

## Install / uninstall

    sudo src/web/install-web.sh      # idempotent; installs the patcher + watcher, applies; rolls back on any failure
    sudo src/web/uninstall-web.sh    # patcher remove (block + link, hash check), watcher, apt hook, units, files, user

Tests (in the container): `tests/web-unit.sh`, `tests/web-install.sh`, `tests/web-auth.sh`, `tests/web-api.sh`; patcher: `tests/patcher-{unit,install,update,fail,uninstall,real-update}.sh`; security fixes: `tests/security-{h1,m1,m2,m3,m4,m5,li}.sh`, `tests/prune.sh`, `tests/builtin-ext.sh`; everything: `tests/run-all.sh`.

## Retention and logs (M6)

Each real switch saves `.debs` and php.ini copies in `/var/lib/clp-phpctl/<ver>/<timestamp>/`. `clp-phpctl prune [--keep N] [--dry-run]` (also run for that version after every successful switch/rollback) keeps the newest N (default 5; `keep_states=N` in `/etc/clp-phpctl/clp-phpctl.conf`, fallback `helper.conf`) and never deletes the state of a pending journal, of `current.json`, the latest rollback target, or the newest CloudPanel-source state. `status` shows saved states and size per version, `doctor` WARNs above `state_warn_mb` (default 500). `/etc/logrotate.d/clp-phpctl` rotates `/var/log/clp-phpctl{,-helper,-patcher}.log` weekly (or above 20 MB), 8 copies, compressed, recreated 0600 root. Test: `tests/prune.sh`.

## Known gaps

- The patcher runs as root and edits panel files (see below); a CloudPanel redesign that moves an anchor line pauses it until `src/patcher` is adapted.
- The web socket is reachable by the `clp` user (nginx workers and the panel's PHP). The web service trusts the nginx auth check; anything running as `clp` can bypass it (it can already read all sessions). Mutations still need the CSRF token, which any `clp` process can compute only from a session cookie value.
- The admin check reads the session snapshot: a user demoted or disabled in the panel keeps access until the session expires. After a panel update all sessions are dropped.
- The check depends on the Symfony session layout (`_security_main`, `App\Entity\User`, `mfaAuthenticated`) and fails closed if it changes (page shows a login redirect loop; check `auth.php`).
- Rate limits are per session (10 mutating calls, 6 doctor runs, 30 status polls per minute) plus a global ceiling (30 / 18 / 90) so one
  session cannot lock the others out. The CSRF token stays a static HMAC of the session id: it protects against cross-origin
  requests (Origin/Sec-Fetch-Site/JSON type are checked too), and a per-request token would not help against script running in the
  panel's own origin, which can fetch `api/csrf` anyway. Job logs hold apt output (no secrets expected).
- `/etc/sudoers.d/cloudpanel` gives `clp` `NOPASSWD: ALL` (CloudPanel default, seen in the test image): the `clp` user is root-equivalent,
  so everything below that treats `clp` as less privileged (patcher edits in clp-owned directories, the web socket group) is hardening, not a boundary.
- The patcher still runs `nginx -t -c` and reloads clp-nginx on a configuration that `clp` controls (`load_module` runs code at parse time).
  That cannot be avoided without not validating the file; it matters only if `clp` ever loses its sudo rights.
- Uninstalling the web add-on keeps the CLI, `/var/lib/clp-phpctl` (saved states, baseline), the logs, the audit log, the Sury source/key
  and any `10-clp-phpctl-<ver>.pref` pin (a PHP version still switched to Sury/distro stays pinned there: switch it back first). The uninstall script lists this.
- Lock files live in the root-only directory `/run/clp-phpctl-locks/` (0700; files 0600); the web service never opens them.
- Plan is side-effect free (private apt environment), so "Nothing has changed yet" in the dialog is literally true.
