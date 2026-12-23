# Changelog

## 0.1.2 - doctor in a modal, one-command install

- Web page: "Run doctor" opens a modal that shows "Doctor is running..." and then the results or the error. The card below
  the table, which was off screen on short screens, is gone.
- `scripts/build-release.sh` also writes `dist/install.sh`, the installer stamped with the release's version, tarball URL and
  sha256. Attach it to the GitHub release with the tarball and `.sha256`; then
  `curl -fsSL .../releases/latest/download/install.sh | sudo bash` installs that release.
- The installer can be piped into bash; a truncated download runs nothing. The form with a tarball and sha256 is unchanged.
- MIT licence (`LICENSE`, included in the release tarball).

## 0.1.1 - patcher works where its sandbox really makes /run read-only

- **Fix:** the patcher service failed `nginx -t` with `open() "/run/clp-nginx.pid" failed (30: Read-only file system)` and
  paused with "nginx config invalid before patching" (seen on Ubuntu 26.04 amd64), so the watcher could not re-apply the
  menu link and nginx block. Its `ReadWritePaths` now includes `/run` and `/var/lib/nginx` (`nginx -t` also chowns its temp
  dirs there). The test container's systemd 255 left `/run` writable in this unit, which is why the tests did not catch it.
- The patcher log drops nginx `[warn]` lines before truncating, so the `[emerg]`/`[error]` line is always visible.
- Test: `tests/patcher-sandbox.sh`.
- Upgrade: run `get-clp-phpctl.sh` with the 0.1.1 tarball. A hand-made `ReadWritePaths=/run` drop-in can then be removed.

## 0.1.0 - installable on existing CloudPanel servers

- `VERSION` is the single source of the version (`clp-phpctl --version`).
- `scripts/build-release.sh` builds `dist/clp-phpctl-<version>.tar.gz` + `.sha256` (server files only, root-owned, no macOS
  metadata, reproducible for a commit).
- `scripts/get-clp-phpctl.sh` installs or upgrades from a tarball or https URL with a required sha256, preflight checks,
  `--cli-only` / `--with-web`, `--allow-untested` (only Ubuntu 24.04 arm64 is tested).
- New `clp-phpctl-uninstall` (`--web-only`, `--keep-pins`); the web uninstaller is now kept on the server.
- Uninstalling the web add-on no longer deletes `/etc/clp-phpctl/clp-phpctl.conf`.
- Tests: `tests/release.sh`.

### web page hides distro targets this release does not ship

- The source selector listed "distro (not available)" for every PHP version the distro archive lacks (on Ubuntu noble all but
  8.3). The web page now leaves it out, and its reason line, using the `unavailable` field of `status --json`, and shows one note
  under the table. A version already on the distro source still shows it. If nothing is left to switch to, the selector is
  replaced by "No other source available"; Rollback stays. Other sources and the CLI are unchanged.

### say why 8.1 and 8.4 cannot be switched

- The web page showed "Used by CloudPanel, switching disabled" for both. `status --json` now has `critical_reason`
  (empty for switchable versions), shown by the web page, human `status` and the CLI `switch` refusal. 8.1: the panel runs on it
  (`clp-php-fpm.service`), and `clpctl` and panel updates call it. 8.4: CloudPanel makes it the default command-line `php`
  (Composer, WP-CLI). The set of blocked versions is unchanged.

### faster `status` (web page sat on "Loading...")

- `status --json` took about 20 s from the CLI and 28 s through the helper with 10 PHP versions: about 30 `apt-cache` calls
  (policy per version for the source, again for the unavailable sources, and the distro version list rebuilt for every version
  because its cache lived in a subshell), each loading the whole package cache.
- `status` now asks apt once (`apt-cache pkgnames php` plus one `apt-cache policy` for all packages) and answers the per-version
  queries from that text, in memory for that run only: nothing new is cached between runs, so nothing is stale after a switch.
  `switch`, `rollback`, `plan` and `doctor` query apt directly as before. Module names are normalised without subprocesses.
- Now about 3 s (CLI and helper); output unchanged. `tests/status-perf.sh` checks the output against the unbatched path
  (test hook `CLP_PHPCTL_TEST_NO_PREFETCH`, inert outside test mode), the number of `apt-cache` calls and a 12 s bound.

### security fixes (review 2026-12-21: H1, M1-M6, L1-L11, I1-I3) and PHP 8.5 fixes

- **H1 crash safety.** Real switch/rollback keep a journal `/var/lib/clp-phpctl/<ver>/pending.json`; traps for
  EXIT/INT/TERM/HUP roll back (idempotent, non-reentrant); new `clp-phpctl recover` (also run first by switch, rollback and the
  helper); `doctor` FAIL "interrupted switch for <ver>". Helper jobs get `RuntimeMaxSec` (1800 s), `KillMode=mixed`,
  `TimeoutStopSec`; the helper forwards SIGTERM to the CLI; `plan` kills the whole process group on timeout and runs recover.
  apt calls: `timeout`, `Acquire::*::Timeout=30`, `Retries=2`, `DPkg::Lock::Timeout=120`. Optional `/etc/clp-phpctl/helper.conf`.
- **M1 basic auth.** `auth_basic off` removed from `/phpctl/` and `/_phpctl_auth` (not needed for the auth subrequest);
  the patcher replaces the old marked block with the new one.
- **M2 plan is a dry run.** `switch --dry-run` and web plan use a private apt environment (`APT_CONFIG`, 0700 temp dir, copy of
  the apt lists); nothing under `/etc/apt`, `/var/lib/apt/lists`, dpkg or the keyring changes.
- **M3 Sury key.** No more `curl -L` + `dpkg -i debsuryorg-archive-keyring`. https-only fetch, pinned fingerprint
  (`src/lib/sury-key.fpr`, `docs/sury-key.md`), keyring `/etc/apt/keyrings/clp-phpctl-sury.gpg`, `signed-by=` list;
  `--accept-sury-key=<fpr>` (CLI only); legacy setups are migrated and `doctor` WARNs about the legacy keyring package.
- **M4 locks.** All locks in `/run/clp-phpctl-locks/` (0700 root), files 0600, repaired at start; old `/run/clp-phpctl*.lock` removed.
- Tests: `tests/security-{h1,m1,m2,m3,m4}.sh`, runner `tests/run-all.sh`.
- **M5 per-admin audit.** `auth.php` returns `X-Phpctl-User`; nginx forwards it with `auth_request_set` + `proxy_set_header`
  (a client-sent value is overwritten); the web service and the helper validate it again and the helper audit line now has
  `actor`, `action`, `args`, `job`, `result`. The job passes actor and job id to the CLI, which writes one `[AUDIT]` line per
  action (`actor=panel:<name> via=unix:<user> action= ver= target= dry_run= job= result= exit=`). CLI runs record the unix user
  (the sudo user when present). Attribution only, never authorization. `tests/security-m5.sh`.
- **M6 retention.** New `clp-phpctl prune [--keep N] [--dry-run]` (default keep 5 per version, `keep_states` in
  `/etc/clp-phpctl/clp-phpctl.conf` or `helper.conf`); runs after every successful switch/rollback; never deletes the state of a
  pending journal, `current.json`, the latest rollback target or the newest CloudPanel-source state. `status` shows saved states
  and size, `doctor` WARNs above `state_warn_mb` (default 500). `/etc/logrotate.d/clp-phpctl` for the three logs. `tests/prune.sh`.
- **PHP 8.5 on Sury.** `opcache`, `lexbor` and `uri` are part of the 8.5 core (no `php8.5-opcache/-lexbor/-uri` package exists);
  they are no longer reported as missing extensions (`BUILTIN_SINCE` in `src/lib/detect.sh`, evidence in the README). Real
  switch 8.5 -> Sury -> rollback verified: nothing was truly missing. `tests/builtin-ext.sh`.
- **Distro message and unavailable sources.** "Ubuntu noble ships php 8.3 only; no php8.5 in distro repos" instead of "no distro
  repository found that serves php8.5"; `status --json` has `unavailable` per version and the web page disables those targets
  and shows the reason (Sury is never marked: its list may not be configured until a plan runs).
- **L1 patcher file operations.** Candidates are staged in the root-only work dir and installed with `install -T` under a random temp
  name (symlinks planted by `clp` are replaced, not written through), re-checked (regular file + sha256) right before the atomic `mv`;
  mode/owner kept; the Twig cache purge refuses to walk through a symlinked `var/cache/prod` or `twig`. Not changed: `nginx -t`/reload still
  parse the clp-controlled config (`clp` has `NOPASSWD: ALL`, I1).
- **L2 web socket trust: not fixed** (needs a signed assertion from `auth.php`; moot while `clp` is root-equivalent, documented in Known gaps).
- **L3 job start race.** A job younger than 15 s is never marked "runner vanished"; job files are written through unique temp names.
- **L4** the job runner is started with `python3 -I`.
- **L5 patcher busy check.** `pgrep -u root -f` with an anchored command line (root's `clp-update` and cloudpanel maintainer scripts only).
- **L6 status endpoint.** The helper serialises `status` runs and serves a result younger than `status_cache_sec` (default 10 s) from a
  root-only cache (dropped when a job starts/ends); the web service limits status polls per session.
- **L7 rate limits per session** with a global ceiling; the CSRF token stays static (documented why).
- **L8 test hooks inert in production.** Every `CLP_PHPCTL_TEST_*`, `CLP_PATCHER_TEST_*`, `CLP_PHPCTL_{STATE,LOG,LOCK,CONF,HELPER_CONF,SURY_FPR_FILE,BLOCK_FILE}`
  override and `helper.conf` `test_pause_after` only work while the root-owned marker `/etc/clp-phpctl/test-mode` exists; the test runner
  creates and removes it (`tests/testmode.sh`); a marker holding a dead pid is ignored.
- **L9 sandboxing.** Patcher service 9.6 -> 4.0, helper@ 7.9 -> 5.0 (`systemd-analyze security`): `ProtectSystem=strict` + `ReadWritePaths` for the
  patcher, capability bounding sets, syscall filters, kernel/clock/hostname protection, `RestrictNamespaces`.
- **L10 fpm restart.** Kept (apt's postinst restarts fpm anyway); the web dialogs now warn and show the number of affected sites.
- **L11 panel-critical list** = 8.1, 8.4 plus the versions in `clp-php-fpm.service` (CLI, helper and web service).
- **I1** documented (Known gaps); **I2** `uninstall-web.sh` lists what it keeps (and keeps a running test's marker); **I3** `doctor --help`/usage say it writes the first-run baseline.
- **Free space.** A real switch refuses to save its state when the file system of `/var/lib/clp-phpctl` has less than `min_free_mb` (default 300) free.
- Tests: `tests/security-li.sh`, `tests/testmode.sh`.
