# clp-phpctl

Root-only Bash CLI that moves one PHP version of a CloudPanel server between package sources
(CloudPanel `+clp-<codename>` builds, Sury `packages.sury.org`, the distro archive) without
breaking CloudPanel.

## Install on an existing CloudPanel server

**Only Ubuntu 24.04 on arm64 has been tested.** Ubuntu/Debian on amd64 or other releases install only with
`--allow-untested`; try that on a disposable server or a clone first. On one user's Ubuntu 26.04 amd64 server a CLI switch of PHP 8.3 to Sury and
back has succeeded; the web page needed the 0.1.1 fix there. That platform is still not covered by the automated tests. The web add-on also patches CloudPanel's nginx vhost
and two header templates, so take a server snapshot before installing on anything that matters.

One command, which installs the latest release (CLI only):

    curl -fsSL https://github.com/christodhunter/clp-php-chooser/releases/latest/download/install.sh | sudo bash

Options go after `bash -s --`, for example to add the web page:

    curl -fsSL https://github.com/christodhunter/clp-php-chooser/releases/latest/download/install.sh | sudo bash -s -- --with-web
    sudo clp-phpctl doctor

A particular version:

    curl -fsSL https://github.com/christodhunter/clp-php-chooser/releases/download/v0.1.2/install.sh | sudo bash -s -- --with-web

These work once a release that contains `install.sh` is published (0.1.2 is the first that builds one). Each release's
`install.sh` downloads that release's tarball over https and installs nothing unless it matches the sha256 built into the
script. This protects against a damaged or swapped tarball, not against a compromised GitHub repository or account, which
could replace the script too. To read it first, download it, inspect it and run `sudo bash install.sh --with-web`.

To install without that: build the release on your own machine (`scripts/build-release.sh` writes
`dist/clp-phpctl-<version>.tar.gz`, `.sha256` and `install.sh`), copy the tarball and `scripts/get-clp-phpctl.sh` to the
server, then pass the checksum from the `.sha256` file:

    sudo bash get-clp-phpctl.sh ./clp-phpctl-0.1.2.tar.gz <sha256>              # CLI only
    sudo bash get-clp-phpctl.sh ./clp-phpctl-0.1.2.tar.gz <sha256> --with-web   # CLI + /phpctl/ page

The first argument may instead be an `https://` URL of the tarball. With an explicit tarball the checksum is required:
take it from a source you trust, not from the same place as an unknown download.

- **Upgrade:** run the one-line command again, or the manual one with the new tarball and checksum. Without `--cli-only`/`--with-web` it keeps what is
  installed. `/etc/clp-phpctl` (configuration, CSRF secret) and `/var/lib/clp-phpctl` (saved states) are kept. It refuses
  while a switch is running or an interrupted one is pending.
- **Uninstall:** `sudo clp-phpctl-uninstall` removes the web add-on and the CLI; `--web-only` removes just the page, helper
  and watcher. It keeps saved states, `clp-phpctl.conf` and logs, and refuses while a PHP version is still pinned to
  Sury/distro (switch it back first, or pass `--keep-pins`). A Sury source and key added by a switch also stay.

## Install from a source tree / run

    sudo src/install.sh              # /usr/local/sbin/clp-phpctl + /usr/local/lib/clp-phpctl
    clp-phpctl status [--json]
    clp-phpctl doctor [--json] [--fix-safe]
    clp-phpctl switch 8.3 sury --dry-run
    clp-phpctl switch 8.3 sury --yes [--allow-missing-ext=a,b]
    clp-phpctl rollback 8.3 [--to <timestamp>]
    clp-phpctl prune [--keep N] [--dry-run]   # delete old saved states (newest 5 per version and all that rollback needs stay)
    clp-phpctl recover                # finish the rollback of a switch that was killed (SIGKILL/OOM/reboot)
    clp-phpctl <command> --help

You can also run `src/clp-phpctl` directly (it finds `src/lib`).

## How it works

- CloudPanel's own pin (`00packages.cloudpanel.io.pref`) is never edited. A switch writes
  `/etc/apt/preferences.d/10-clp-phpctl-<ver>.pref` (`Package: php<ver>*`, priority 1001) for the
  target origin; switching back to `cloudpanel` deletes it. `php-common` is never touched.
- Before anything changes: pre-state (package list, extensions, php.ini copies, pool md5s,
  conf.d links, apt policy, the exact `.deb`s) is saved in `/var/lib/clp-phpctl/<ver>/<timestamp>/`.
- Every loaded extension is mapped to the target source up front (`php<ver>-<ext>` package, provided
  by `php<ver>-common`, or built in). No equivalent: abort, unless `--allow-missing-ext`.
- `apt-get -s install` must show no removal of `cloudpanel`, `php-common` or other PHP versions.
- After the install the saved php.ini files are restored, duplicate `extension=` lines (now loaded
  from conf.d) are commented out (`php.ini.clporig` backup), `php-fpm<ver> -t` runs and fpm restarts.
- Verification (pool ports, pool md5s, extensions, panel, dpkg/apt). Any failure after the install
  starts triggers an automatic rollback from the saved `.deb`s.
- `switch --dry-run` (and the web "Plan") runs in a private apt environment (0700 temp dir with copies of the apt
  sources/preferences/lists and the candidate Sury list + pin, selected through `APT_CONFIG`): it does not touch
  `/etc/apt`, `/var/lib/apt/lists`, dpkg or the keyring of the live system.
- Crash safety: a real switch/rollback writes a journal `/var/lib/clp-phpctl/<ver>/pending.json` before its first change
  and removes it after success or a completed rollback. SIGINT/SIGTERM/SIGHUP trigger the rollback (trap, idempotent);
  after SIGKILL/OOM/reboot the journal stays, `doctor` reports FAIL "interrupted switch" and `clp-phpctl recover`
  (also run first by switch, rollback and the web helper) finishes it. Network-touching apt calls use timeouts.
- Sury key: fetched over https only, its fingerprint must equal `src/lib/sury-key.fpr` (provenance: `docs/sury-key.md`),
  installed as `/etc/apt/keyrings/clp-phpctl-sury.gpg` and used only through `signed-by=`. The legacy
  `debsuryorg-archive-keyring` package is never installed or removed by this tool (`doctor` warns if it is present).
  `switch ... --accept-sury-key=<40-hex fingerprint>` (CLI only) accepts a rotated key you verified yourself.
- Saved states are pruned after each successful switch/rollback (`clp-phpctl prune`, default newest 5 per version, `keep_states=N`
  in `/etc/clp-phpctl/clp-phpctl.conf` or `helper.conf`). Never pruned: the state of a pending journal, of `current.json`, the
  latest rollback target and the newest CloudPanel-source state. `status`/`doctor` show the disk used (`state_warn_mb`, default 500).
  `/etc/logrotate.d/clp-phpctl` rotates the three logs weekly (8 copies, compressed).
- Audit: every mutating action leaves one `[AUDIT]` line in `/var/log/clp-phpctl.log` with actor (panel admin name when started
  from the web page, else the unix user, the sudo user if any), action, version, target, job id and result; the helper log
  `/var/log/clp-phpctl-helper.log` has the same actor/job per request (see `docs/web-addon.md`).
- Core modules: from PHP 8.5 on `opcache`, `lexbor` and `uri` are compiled into the core and have no package. They count as
  provided when planning (list `BUILTIN_SINCE` in `src/lib/detect.sh`). Evidence: Sury and CloudPanel have no
  `php8.5-opcache`, `-lexbor` or `-uri` package (`apt-cache pkgnames php8.5-`), and `php8.5 -m` after a real switch to Sury 8.5.14
  lists `Zend OPcache`, `lexbor` and `uri` with the same module set as CloudPanel's build (plus `igbinary`, `msgpack` from Sury).
  A wrong entry cannot hide a loss: verification fails and rolls back if a previously loaded module is gone.
- Sources the repositories cannot serve are shown as unavailable (`status --json` `unavailable`, greyed out on the web page),
  e.g. Ubuntu noble has php 8.3 only in its distro repos, so php8.5 `distro` is refused with that message.
- `switch` refuses 8.1 (the panel runs on it; `clpctl` and panel updates call it) and 8.4 (CloudPanel makes it the default
  command-line `php`, which Composer and WP-CLI run on) without `--i-know-the-panel-depends-on-this`. `status --json`
  gives the reason as `critical_reason` (also shown by `status` and the web page). The list is
  8.1 and 8.4 plus any version the panel's own `clp-php-fpm.service` runs (read from its `ExecStart=`), so a CloudPanel that
  moves its panel to another PHP stays protected; the fixed pair is never removed. The helper and the web service use the same rule.
- Before a real switch saves its state, the file system of `/var/lib/clp-phpctl` must have `min_free_mb` free (default 300,
  `/etc/clp-phpctl/clp-phpctl.conf`); otherwise the switch stops with a clear message and nothing changes (`clp-phpctl prune --keep 1` frees space).
- `doctor` is read-only except for one thing: on its first run it records the SHA-256 of CloudPanel's pin file in
  `/var/lib/clp-phpctl/cloudpanel-pref.sha256` (root-only baseline, trust on first use).
- After a switch `php<ver>-fpm` is restarted (apt's own postinst restarts it too, so reload would not help): requests in flight
  on that version are dropped for a few seconds. The web dialog says so and shows how many sites use that version.
- The add-on assumes CloudPanel's own sudoers line `clp ALL=(ALL) NOPASSWD: ALL` (an upstream default): the `clp` user (panel PHP,
  nginx workers) is already root-equivalent, so the review items about `clp` abusing the patcher or the web socket describe
  defence in depth, not a boundary (see docs/web-addon.md, Known gaps).

## Exit codes

| code | meaning |
|---|---|
| 0 | ok (doctor: all PASS; switch: done or already on that source) |
| 1 | failed or aborted; system unchanged or rolled back (doctor: at least one WARN) |
| 2 | refused (panel-critical version, doctor FAIL, nothing to roll back); doctor: at least one FAIL |
| 3 | usage error |
| 4 | not root |
| 5 | another mutating command holds `/run/clp-phpctl-locks/clp-phpctl.lock` (root-only 0700 directory) |
| 6 | switch failed and the automatic rollback / `recover` also failed (manual action needed) |

`--json` prints one JSON document on stdout (`status`: `versions[]`; `doctor`: `checks[]`;
`switch`/`rollback`: `ok`, `exit_code`, `message`, `steps[]`, `warnings[]`, ...). Logs: `/var/log/clp-phpctl.log`.

## Test sites

The default baseline (`./clp.sh restore baseline-wp-sites`) has WordPress on PHP 8.2, 8.3 and 8.5:
https://wp82.localhost:8444/, https://wp83.localhost:8444/, https://wp85.localhost:8444/ (self-signed certificate,
logins in `test-sites/credentials.txt`, not committed). Each footer shows the running PHP version.
`test-sites/setup-wp-sites.sh` creates them (safe to re-run); `test-sites/verify.sh` checks them from the host.

## Tests

    docker exec clp-test bash /workspace/tests/unit.sh          # pure logic, fixtures in tests/fixtures
    docker exec clp-test bash /workspace/tests/integration.sh   # needs the clean CloudPanel baseline

    scripts/build-release.sh                                    # host; tests/release.sh needs the tarball
    docker exec clp-test bash /workspace/tests/run-all.sh       # every suite incl. tests/security-*.sh (h1, m1-m5, li), prune.sh, builtin-ext.sh, status-perf.sh, release.sh (~40 min)

Test hooks (`CLP_PHPCTL_TEST_FAIL_AFTER_INSTALL=1`, `CLP_PHPCTL_TEST_MISSING_EXT=a,b`,
`CLP_PHPCTL_TEST_PAUSE_AFTER=<begun|prestate|sources|pin|pin_written|install|installed|plan_env>` (sleeps there so a test can
signal the CLI), `CLP_PHPCTL_TEST_NO_PREFETCH=1` (`status` without the batched apt query), `CLP_PHPCTL_TEST_SURY_KEY_URL`, `CLP_PHPCTL_SURY_FPR_FILE`, `CLP_PATCHER_TEST_*`, `helper.conf` `test_pause_after`,
and the path overrides `CLP_PHPCTL_{STATE,LOG,LOCK,CONF,HELPER_CONF,BLOCK_FILE}`) are **inert in production**: they only count while
the root-owned marker file `/etc/clp-phpctl/test-mode` exists (regular file, not a symlink, owner root, not group/other-writable;
if it contains a pid, that process must be alive, so a marker left by a finished test run expires by itself). `tests/run-all.sh`
creates and removes it; a single suite started by hand creates it for its own lifetime (`tests/testmode.sh`). An environment
inherited through `sudo`/cron can therefore not switch a hook on.

## Web page

An admin page at `/phpctl/` (nginx auth_request, unprivileged web service, root helper): see `docs/web-addon.md`. Install with `sudo src/web/install-web.sh`.
The installer also adds a "PHP Sources" link to the CloudPanel header (admins only) and a watcher (`clp-phpctl-patcher`, systemd path + timer + apt hook) that re-applies the link and nginx block after CloudPanel updates. It pauses and leaves files untouched if CloudPanel's files changed shape (`clp-phpctl doctor` shows why). Remove with `sudo src/web/uninstall-web.sh`. Details: `docs/web-addon.md`.

## License

MIT, see [LICENSE](LICENSE).

This project is not affiliated with or endorsed by CloudPanel. Take a server snapshot before switching a PHP version.
