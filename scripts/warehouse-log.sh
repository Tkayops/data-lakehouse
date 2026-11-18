#!/bin/sh
# The warehouse's server log (connections, slow statements, errors, pgAudit lines). It goes to files in the volume
# warehouse-logs, one per weekday (a week is kept), so `docker compose logs warehouse` shows only start-up.
#
#   scripts/warehouse-log.sh            the last 100 lines of today's log
#   scripts/warehouse-log.sh 500        the last 500
#   scripts/warehouse-log.sh -f         follow it
set -eu
cd "$(dirname "$0")/.."
case "${1:-100}" in
  -f) exec docker compose exec warehouse sh -c 'tail -F "/var/log/postgresql/hdw/postgresql-$(date +%a).log"' ;;
  *)  exec docker compose exec warehouse sh -c "tail -n ${1:-100} \"/var/log/postgresql/hdw/postgresql-\$(date +%a).log\"" ;;
esac
