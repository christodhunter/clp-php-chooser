#!/usr/bin/env bash
# Helper for the CloudPanel test container.
#   ./clp.sh up                 build (if needed) and start; first boot installs CloudPanel (~5-10 min)
#   ./clp.sh logs               follow the first-boot install log
#   ./clp.sh status             container state + install marker + PHP versions
#   ./clp.sh shell              root shell inside the container
#   ./clp.sh stop | start       keeps all state
#   ./clp.sh snapshot [name]    stop, commit the filesystem to clp-test:snap-<name>, start again
#   ./clp.sh snapshots          list snapshots
#   ./clp.sh restore <name>     recreate the container from a snapshot
#   ./clp.sh reset              destroy the container (asks first); next `up` reinstalls from scratch
set -euo pipefail
cd "$(dirname "$0")"

C=clp-test
dc() { docker compose "$@"; }
exists() { docker container inspect "$C" >/dev/null 2>&1; }

case "${1:-}" in
  up)
    if exists; then dc start; else dc up -d --build; fi
    echo "Panel: https://localhost:8443 (self-signed cert). Install log: ./clp.sh logs"
    ;;
  logs)
    docker exec "$C" tail -n 200 -f /var/log/clp-firstboot.log
    ;;
  status)
    docker ps -a --filter "name=^${C}$" --format '{{.Names}}  {{.Status}}  {{.Image}}'
    docker exec "$C" bash -c '
      if [ -f /var/lib/clp-installed ]; then echo "CloudPanel: installed"; else echo "CloudPanel: NOT installed yet (./clp.sh logs)"; fi
      echo "PHP: $(ls /etc/php 2>/dev/null | tr "\n" " ")"
      systemctl is-active nginx clp-nginx clp-php-fpm mysql 2>/dev/null | paste -sd" " || true'
    ;;
  shell)
    exec docker exec -it "$C" bash -l
    ;;
  stop)  dc stop ;;
  start) dc start ;;
  snapshot)
    name="${2:-$(date +%Y%m%d-%H%M%S)}"
    exists || { echo "No container." >&2; exit 1; }
    echo "Stopping for a consistent snapshot..."
    dc stop
    docker commit "$C" "clp-test:snap-${name}" >/dev/null
    dc start
    echo "Snapshot saved: clp-test:snap-${name}"
    ;;
  snapshots)
    docker images clp-test --format '{{.Tag}}\t{{.CreatedSince}}\t{{.Size}}' | grep '^snap-' || echo "(none)"
    ;;
  restore)
    name="${2:?usage: ./clp.sh restore <name>}"
    docker image inspect "clp-test:snap-${name}" >/dev/null
    CLP_IMAGE="clp-test:snap-${name}" dc up -d --force-recreate --no-build
    echo "Restored from clp-test:snap-${name}"
    echo "Note: later 'up' keeps using this container; snapshots are plain images."
    ;;
  reset)
    read -r -p "Delete container $C and ALL its CloudPanel data? [y/N] " a
    [ "$a" = y ] || { echo "Aborted."; exit 1; }
    dc down
    ;;
  *)
    sed -n '2,11p' "$0"
    exit 1
    ;;
esac
