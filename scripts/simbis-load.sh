#!/bin/sh
# Restore a SIMBIS dump into the source MariaDB, and load its patients into the warehouse (migration 032, slice 1).
# The password comes from .env via the environment, never a command line. Synthetic or sample data on a laptop; the
# real 14 GB dump is restored on the server.
#   scripts/simbis-load.sh restore /path/to/bliss_simbis.sql        (.gz is decompressed on the fly)
#   scripts/simbis-load.sh run                                      copy master_customer into staging
#   scripts/simbis-load.sh mysql                                    an interactive MariaDB shell
set -eu
cd "$(dirname "$0")/.."
export DOCKER_CONTEXT="${DOCKER_CONTEXT:-default}"
PROFILES="--profile core --profile simbis"
dc() { docker compose $PROFILES "$@"; }
[ -f .env ] || { echo "no .env: run scripts/init-env.sh"; exit 1; }
pw() { grep '^SIMBIS_SOURCE_PASSWORD=' .env | cut -d= -f2-; }

case "${1:-}" in
  restore)
    [ -n "${2:-}" ] && [ -f "$2" ] || { echo "usage: $0 restore <dump.sql[.gz]>"; exit 1; }
    dc up -d simbis-source
    echo "waiting for MariaDB…"
    until dc exec -T simbis-source healthcheck.sh --connect --innodb_initialized >/dev/null 2>&1; do sleep 2; done
    echo "restoring $2 (this can take a while for a large dump)…"
    case "$2" in
      *.gz) gzip -dc "$2" | SIMBIS_PW="$(pw)" dc exec -T -e MYSQL_PWD="$(pw)" simbis-source mariadb -uroot bliss_simbis ;;
      *)    SIMBIS_PW="$(pw)" dc exec -T -e MYSQL_PWD="$(pw)" simbis-source mariadb -uroot bliss_simbis < "$2" ;;
    esac
    echo "restored."
    ;;
  run)
    shift
    dc run --rm simbis-load "$@"
    ;;
  mysql)
    dc exec -e MYSQL_PWD="$(pw)" simbis-source mariadb -uroot bliss_simbis
    ;;
  *)
    echo "usage: $0 {restore <dump>|run [--since DATE]|mysql}"; exit 1 ;;
esac
