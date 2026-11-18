#!/bin/sh
# Sets up one data scientist's own logins for the workbench (checklist 1.12), so the warehouse's pgAudit log and
# MLflow record the person, not a shared account:
#   - a warehouse login ml_<name>, a member of hdw_ml (schemas ml and mart, read-only), with hdw_ml's limits and
#     every read audited (pgaudit.log = read);
#   - an MLflow user <name>: reads everything, runs their own experiments, cannot approve models;
#   - both passwords, random, in the hub's state volume (ml/jupyterhub/people.py), where JupyterHub hands them to
#     that person's notebook server only. No password is printed or written to the repository.
# Running it again for the same person replaces both passwords (the person restarts their server).
#
#   scripts/add-ml-user.sh NAME       NAME as the person signs in to JupyterHub (Keycloak username; dev: scientist)
#   scripts/add-ml-user.sh --list     who has workbench logins (for the access review, checklist 1.13)
# Remove with scripts/remove-ml-user.sh NAME. Needs the core and ml profiles running.
set -eu
cd "$(dirname "$0")/.."
compose="docker compose --profile core --profile ml"
if [ "${1:-}" = "--list" ]; then
  $compose run --rm --no-deps -T --entrypoint python3 jupyterhub /srv/jupyterhub/people.py list
  $compose exec -T warehouse psql -U postgres -d hdw -Atc \
    "SELECT r.rolname, coalesce(shobj_description(r.oid, 'pg_authid'), '') FROM pg_roles r
      WHERE pg_has_role(r.oid, 'hdw_ml', 'MEMBER') AND r.rolname <> 'hdw_ml' AND NOT r.rolsuper ORDER BY 1"
  exit 0
fi
name=${1:?usage: scripts/add-ml-user.sh NAME | --list}
case "$name" in *[!A-Za-z0-9._@-]*|'') echo "NAME may contain letters, digits and . _ @ - only"; exit 1 ;; esac
role=ml_$(printf '%s' "$name" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9\n' '_' | cut -c1-60)
creds=$(python3 -c "
import datetime, json, secrets, sys
print(json.dumps({'db_role': sys.argv[1], 'db_password': secrets.token_urlsafe(32),
                  'mlflow_password': secrets.token_urlsafe(32), 'added': datetime.date.today().isoformat()}))" "$role")
field() { printf '%s' "$creds" | python3 -c "import json,sys; print(json.load(sys.stdin)[sys.argv[1]])" "$1"; }

# 1. Warehouse login. The SQL goes on stdin, so the password is never in a process list; pgAudit redacts it.
field db_password | python3 -c "
import sys
role, name, pw = sys.argv[1], sys.argv[2], sys.stdin.read().strip()
q = lambda s: \"'\" + s.replace(\"'\", \"''\") + \"'\"
print(f'''SELECT format('CREATE ROLE %I LOGIN IN ROLE hdw_ml', {q(role)}) WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = {q(role)}) \\\\gexec
ALTER ROLE \"{role}\" WITH LOGIN PASSWORD {q(pw)} CONNECTION LIMIT 5;
ALTER ROLE \"{role}\" SET statement_timeout = '5min';
ALTER ROLE \"{role}\" SET idle_in_transaction_session_timeout = '10min';
ALTER ROLE \"{role}\" SET default_transaction_read_only = on;
ALTER ROLE \"{role}\" SET pgaudit.log = 'read';
COMMENT ON ROLE \"{role}\" IS {q('Workbench login of ' + name + ' (scripts/add-ml-user.sh)')};''')
" "$role" "$name" | $compose exec -T warehouse psql -v ON_ERROR_STOP=1 -q -U postgres -d hdw
echo "warehouse: login $role (member of hdw_ml) is ready"

# 2. MLflow user.
field mlflow_password | $compose run --rm --no-deps -T mlflow-init --person "$name" 2>&1 | grep -v -E 'Container|^$'

# 3. Hand both to JupyterHub.
printf '%s' "$creds" | $compose run --rm --no-deps -T --entrypoint python3 jupyterhub /srv/jupyterhub/people.py add "$name"
echo "done: $name signs in to JupyterHub and (re)starts their server; the logins are theirs alone"
