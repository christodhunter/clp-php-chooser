# clp-php-chooser

Add-on for CloudPanel that switches PHP versions between CloudPanel's packages and other sources (Sury, distro), so PHP updates don't depend on the CloudPanel team.

## Working rules

- **Always use sub agents for tests.** Run probes, and run tests through the Agent tool, not directly in the main session. The main session plans, delegates, reviews results and talks to the user.
- **Sub agents run on sonnet with low effort** (`model: "sonnet"`, `effort: "low"`) wherever possible. Only start another agent, or use a different model or effort, with the user's consent.
- Test CloudPanel runs in Docker as container `clp-test` (UI at https://localhost:8443/). Build and run files live in this folder (`Dockerfile`, `docker-compose.yml`, `clp.sh`).
- **Default test baseline: `clp-test:snap-baseline-wp-sites`** (CloudPanel with the CLI and web add-on installed, `test-php.local` on PHP 8.3, three WordPress sites, one admin account so a restore keeps the login). Reset with `./clp.sh restore baseline-wp-sites`. Never snapshot or stop the container while a test run is in progress. Recreating the container (restore, reset, compose down/up) loses state; `stop`/`start` keeps it.
  - WordPress sites (self-signed certificate; `/wp-admin/` for the dashboard): https://wp82.localhost:8444/ (PHP 8.2), https://wp83.localhost:8444/ (PHP 8.3), https://wp85.localhost:8444/ (PHP 8.5). Ports are bound to 127.0.0.1. Passwords are in `test-sites/credentials.txt` (never print or commit). Rebuild with `./test-sites/setup-wp-sites.sh`, check with `./test-sites/verify.sh`.
- Probes against the container are read-only unless the task says otherwise.
