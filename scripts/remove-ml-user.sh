#!/bin/sh
# Offboards a data scientist from the workbench (the reverse of scripts/add-ml-user.sh):
#   1. JupyterHub no longer starts a notebook server for them (their logins are removed from the hub's state);
#   2. their warehouse login is dropped, after ending its open sessions;
#   3. their MLflow user is deleted. Their runs and experiments stay, for the record.
# Their Keycloak account and Unix home directory are not touched. Needs the core and ml profiles running.
#
#   scripts/remove-ml-user.sh NAME
set -eu
cd "$(dirname "$0")/.."
compose="docker compose --profile core --profile ml"
name=${1:?usage: scripts/remove-ml-user.sh NAME}
case "$name" in *[!A-Za-z0-9._@-]*) echo "NAME may contain letters, digits and . _ @ - only"; exit 1 ;; esac
role=ml_$(printf '%s' "$name" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9\n' '_' | cut -c1-60)

$compose run --rm --no-deps -T --entrypoint python3 jupyterhub /srv/jupyterhub/people.py remove "$name"
$compose exec -T warehouse psql -v ON_ERROR_STOP=1 -q -U postgres -d hdw -v role="$role" <<'SQL'
SELECT count(pg_terminate_backend(pid)) AS sessions_ended FROM pg_stat_activity WHERE usename = :'role' \gset
SELECT format('DROP OWNED BY %I', :'role') WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'role') \gexec
SELECT format('DROP ROLE %I', :'role') WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'role') \gexec
SQL
echo "warehouse: login $role dropped (if it existed)"
$compose run --rm --no-deps -T mlflow-init --remove-person "$name" 2>&1 | grep -v -E 'Container|^$'
echo "done: $name is off the workbench; their notebook server, if running, loses database access now and stops when idle"
