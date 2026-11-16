#!/bin/bash
# Creates the change-data-capture login for Debezium. Runs once, on first start of the demo source database.
set -euo pipefail
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" -v pw="${DEBEZIUM_PASSWORD:?}" <<'SQL'
SELECT format('CREATE ROLE debezium WITH LOGIN REPLICATION PASSWORD %L', :'pw') \gexec
SQL
