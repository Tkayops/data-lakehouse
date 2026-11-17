#!/bin/bash
# Creates one database + one owning login per platform tool on the shared metadata Postgres (meta-db).
# Runs once, on the first start of an empty data volume (docker-entrypoint-initdb.d). Safe to re-run to add a
# tool to an existing volume: docker compose exec meta-db bash /docker-entrypoint-initdb.d/10-tool-databases.sh
# Passwords come from the container environment; psql variables quote them, so no value is ever
# spliced into SQL text.
set -euo pipefail

create_tool_db() {
  local db="$1" user="$2" pw="$3"
  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres \
       -v db="$db" -v usr="$user" -v pw="$pw" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', :'usr', :'pw')
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'usr') \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'db', :'usr')
 WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'db') \gexec
SELECT format('REVOKE ALL ON DATABASE %I FROM PUBLIC', :'db') \gexec
SELECT format('GRANT CONNECT, TEMPORARY ON DATABASE %I TO %I', :'db', :'usr') \gexec
SQL
  echo "meta-db: database '$db' owned by '$user' is ready"
}

create_tool_db keycloak keycloak "${KEYCLOAK_DB_PASSWORD:?KEYCLOAK_DB_PASSWORD is required}"
create_tool_db airflow  airflow  "${AIRFLOW_DB_PASSWORD:?AIRFLOW_DB_PASSWORD is required}"
create_tool_db superset superset "${SUPERSET_DB_PASSWORD:?SUPERSET_DB_PASSWORD is required}"
create_tool_db mlflow   mlflow   "${MLFLOW_DB_PASSWORD:?MLFLOW_DB_PASSWORD is required}"
create_tool_db mlflow_auth mlflow "${MLFLOW_DB_PASSWORD:?MLFLOW_DB_PASSWORD is required}"  # MLflow sign-in
create_tool_db hapi     hapi     "${HAPI_DB_PASSWORD:?HAPI_DB_PASSWORD is required}"
