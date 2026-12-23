#!/usr/bin/env bash
# Runs once (guarded by /var/lib/clp-installed) from clp-firstboot.service.
# Downloads the official CloudPanel CE installer, verifies the pinned sha256
# and runs it. Progress: docker exec clp-test tail -f /var/log/clp-firstboot.log
set -euo pipefail

# shellcheck disable=SC1091
. /etc/clp-container.env

exec > >(tee -a /var/log/clp-firstboot.log) 2>&1
echo "== $(date -Is) CloudPanel first-boot install (DB_ENGINE=${DB_ENGINE})"

cd /root

# Wait for DNS/network (up to ~60s).
for _ in $(seq 1 30); do
  curl -fsS -o /dev/null https://installer.cloudpanel.io/ce/v2/install.sh && break
  sleep 2
done

curl -fsS https://installer.cloudpanel.io/ce/v2/install.sh -o install.sh
if ! echo "${INSTALLER_SHA256}  install.sh" | sha256sum -c -; then
  echo "!! Installer checksum differs from the pinned INSTALLER_SHA256." >&2
  echo "!! Get the current hash from https://www.cloudpanel.io/docs/v2/getting-started/other/" >&2
  echo "!! and rebuild with --build-arg INSTALLER_SHA256=<hash>." >&2
  exit 1
fi

DB_ENGINE="${DB_ENGINE}" bash install.sh

# install.sh exits 0 even when dpkg fails to configure a package; don't mark
# the install done if anything is left half-configured.
if [ -n "$(dpkg --audit)" ]; then
  dpkg --audit >&2
  echo "!! dpkg reports unconfigured packages; CloudPanel install is incomplete." >&2
  exit 1
fi

touch /var/lib/clp-installed
echo "== $(date -Is) CloudPanel installed. Open https://localhost:8443"
