#!/bin/sh
# Secrets vault (OpenBao, profile vault; checklist 5.6). Prints no secret.
#
#   scripts/bao.sh init           start OpenBao, initialise it (3 unseal key shares, 2 needed), unseal it and set it up:
#                                 the kv store hdw/, policies, the database secrets engine for notebook logins and
#                                 JupyterHub's AppRole; then import the secrets (as `import`). Idempotent.
#   scripts/bao.sh unseal         after OpenBao restarts (it always starts sealed)
#   scripts/bao.sh status
#   scripts/bao.sh import         copy .env, exchange/partners.env and identity/keycloak/dev-users.env into hdw/
#   scripts/bao.sh compose ARGS   docker compose with the secrets from OpenBao instead of .env: they are written to a
#                                 file readable only by you in memory (XDG_RUNTIME_DIR or /dev/shm) for the command's
#                                 duration, then deleted. Once this works, .env can be removed from a server.
#   scripts/bao.sh rotate KEY     a new random value for KEY in OpenBao; says which services to recreate
#   scripts/bao.sh test-ml-login NAME   issue a short-lived warehouse login for NAME, use it, revoke it
#   scripts/bao.sh render ENV PARTNERS  write the secrets to these files (owner-only): for scripts/realdata.sh
# It signs in with BAO_TOKEN when set (an operator's own token); otherwise with the root token in .bao/init.json.
#
# On this laptop the unseal key shares and the root token are kept in .bao/init.json (git-ignored, owner-only). On a
# server, give each share to a different person and delete the file: OpenBao then needs two of them after a restart.
set -eu
cd "$(dirname "$0")/.."
umask 077
compose="docker compose --profile core --profile vault"
STATE=.bao/init.json
bao() { $compose exec -T -e BAO_TOKEN openbao bao "$@"; }
field() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d[sys.argv[2]][int(sys.argv[3])] if len(sys.argv) > 3 else d[sys.argv[2]])" "$@"; }
# The operator's own token (BAO_TOKEN, e.g. after `bao login`) if set; on this laptop, the root token in .bao/init.json.
root() {
  if [ -z "${BAO_TOKEN:-}" ]; then
    [ -f "$STATE" ] || { echo "set BAO_TOKEN to your OpenBao token (no $STATE on this machine)"; exit 1; }
    BAO_TOKEN=$(field "$STATE" root_token)
  fi
  export BAO_TOKEN
}
# Writes the secrets for docker compose to $1 (env) and $2 (exchange partners), owner-only.
render() {
  root
  for pair in "env $1" "partners $2"; do
    name=${pair%% *}; out=${pair#* }
    : > "$out"; chmod 600 "$out"
    (bao kv get -mount=hdw -format=json "$name" 2>/dev/null || echo '{"data": {"data": {}}}') | python3 -c "
import json, sys
for k, v in json.load(sys.stdin)['data']['data'].items():
    print(f'{k}={v}')" > "$out"
  done
}
sealed() { [ "$( (bao status -format=json 2>/dev/null || true) | python3 -c 'import json,sys; print(json.load(sys.stdin)["sealed"])')" = "True" ]; }

start() {
  sh scripts/make-certs.sh >/dev/null
  $compose up -d openbao >/dev/null 2>&1
  # bao status: 0 unsealed, 2 sealed, 1 not answering yet.
  for i in $(seq 1 60); do rc=0; bao status >/dev/null 2>&1 || rc=$?; [ "$rc" -ne 1 ] && break; sleep 2; done
}

unseal() {
  [ -f "$STATE" ] || { echo "no $STATE: the key holders unseal OpenBao with: docker compose --profile vault exec openbao bao operator unseal"; exit 1; }
  if sealed; then
    # Each share goes on stdin (key=-), never on a command line.
    for i in 0 1; do field "$STATE" unseal_keys_b64 "$i" | tr -d '\n' | bao write sys/unseal key=- >/dev/null; done
  fi
  sealed && { echo "OpenBao is still sealed"; exit 1; }
  echo "OpenBao is unsealed"
}

import() {
  root
  for pair in "env .env" "partners exchange/partners.env" "dev-users identity/keycloak/dev-users.env"; do
    name=${pair%% *}; file=${pair#* }
    [ -f "$file" ] || continue
    python3 - "$file" <<'PY' | bao kv put -mount=hdw "$name" - >/dev/null
import json, sys
values = {}
for line in open(sys.argv[1]):
    line = line.rstrip("\n")
    if line and not line.startswith("#") and "=" in line:
        k, v = line.split("=", 1)
        values[k] = v
print(json.dumps(values))
PY
    echo "imported $file into hdw/$name ($(grep -c '^[A-Z]' "$file") settings)"
  done
}

setup() {
  root
  bao secrets list -format=json | grep -q '"hdw/"' || bao secrets enable -path=hdw -version=2 kv >/dev/null
  bao auth list -format=json | grep -q '"approle/"' || bao auth enable approle >/dev/null
  bao secrets list -format=json | grep -q '"database/"' || bao secrets enable database >/dev/null
  printf '%s\n' 'path "hdw/data/*" { capabilities = ["read"] }' 'path "hdw/metadata/*" { capabilities = ["list", "read"] }' \
    | bao policy write hdw-deploy - >/dev/null
  printf '%s\n' 'path "database/creds/ml-person" { capabilities = ["read"] }' | bao policy write hdw-ml-person - >/dev/null
  printf '%s\n' 'path "auth/token/create" { capabilities = ["create", "update"] }' | bao policy write hdw-jupyterhub - >/dev/null
  # Notebook logins: OpenBao logs in to the warehouse as hdw_vault (migration 028) with a password only it knows.
  # Their names carry the person (the display name JupyterHub gives the child token), v-<person>-<random>, so the
  # pgAudit log names who read what.
  pw=$(python3 -c "import secrets; print(secrets.token_urlsafe(32))")
  printf "ALTER ROLE hdw_vault WITH LOGIN PASSWORD '%s';\n" "$pw" | $compose exec -T warehouse psql -q -U postgres -d hdw
  printf '%s' "$pw" | bao write database/config/warehouse plugin_name=postgresql-database-plugin \
    connection_url='postgresql://{{username}}:{{password}}@warehouse:5432/hdw?sslmode=require' \
    username=hdw_vault password=- password_authentication=scram-sha-256 allowed_roles=ml-person \
    username_template='v-{{.DisplayName | replace "token-" "" | truncate 40}}-{{random 8 | lowercase}}' >/dev/null
  bao write -f database/rotate-root/warehouse >/dev/null
  bao write database/roles/ml-person db_name=warehouse default_ttl=8h max_ttl=24h \
    creation_statements="CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}' IN ROLE hdw_ml CONNECTION LIMIT 5; SELECT governance.configure_ml_login('{{name}}');" \
    revocation_statements="SELECT governance.drop_ml_login('{{name}}');" >/dev/null
  # JupyterHub signs in with an AppRole and asks for a login per person (ml/jupyterhub/jupyterhub_config.py).
  bao write auth/approle/role/jupyterhub token_policies=hdw-jupyterhub,hdw-ml-person token_ttl=1h token_max_ttl=4h >/dev/null
  if ! grep -q '^HDW_BAO_HUB_SECRET_ID=.' .env 2>/dev/null; then
    role_id=$(bao read -field=role_id auth/approle/role/jupyterhub/role-id)
    secret_id=$(bao write -f -field=secret_id auth/approle/role/jupyterhub/secret-id)
    sed -i '/^HDW_BAO_HUB_ROLE_ID=/d; /^HDW_BAO_HUB_SECRET_ID=/d' .env
    printf 'HDW_BAO_HUB_ROLE_ID=%s\nHDW_BAO_HUB_SECRET_ID=%s\n' "$role_id" "$secret_id" >> .env
    echo "JupyterHub's AppRole written to .env (HDW_BAO_HUB_ROLE_ID, HDW_BAO_HUB_SECRET_ID)"
  fi
  echo "OpenBao set up: kv hdw/, policies, database role ml-person (8 h logins), AppRole jupyterhub"
}

case "${1:-}" in
  init)
    start
    if ! (bao status -format=json 2>/dev/null || true) | grep -q '"initialized": true'; then
      mkdir -p .bao
      bao operator init -key-shares=3 -key-threshold=2 -format=json > "$STATE.tmp"
      mv "$STATE.tmp" "$STATE"
      chmod 600 "$STATE"
      echo "OpenBao initialised: 3 unseal key shares (2 needed) and the root token are in $STATE"
    fi
    unseal
    setup
    import
    ;;
  unseal) start; unseal ;;
  status) (bao status || true) | grep -E 'Initialized|Sealed|Version|Total Shares|Threshold' ;;
  import) import ;;
  compose)
    shift
    dir=${XDG_RUNTIME_DIR:-/dev/shm}
    envfile=$(mktemp "$dir/hdw-env.XXXXXX")
    partners=$(mktemp "$dir/hdw-partners.XXXXXX")
    trap 'rm -f "$envfile" "$partners"' EXIT INT TERM
    render "$envfile" "$partners"
    unset BAO_TOKEN
    docker compose --env-file "$envfile" "$@"
    ;;
  render) render "${2:?usage: scripts/bao.sh render ENV PARTNERS}" "${3:?}" ;;
  rotate)
    key=${2:?usage: scripts/bao.sh rotate KEY}
    root
    bao kv get -mount=hdw -format=json env | python3 -c "import json,sys; sys.exit(0 if sys.argv[1] in json.load(sys.stdin)['data']['data'] else 1)" "$key" \
      || { echo "$key is not in hdw/env"; exit 1; }
    python3 -c "
import json, secrets, sys
v = secrets.token_urlsafe(24) + ('A1!' if sys.argv[1].startswith('OPENSEARCH_') else '')
print(json.dumps({sys.argv[1]: v}))" "$key" | bao kv patch -mount=hdw env - >/dev/null
    users=$(grep -l -- "\${$key" docker-compose.yml compose/*.yml | xargs python3 -c "
import re, sys
key = sys.argv[1]; out = set()
for path in sys.argv[2:]:
    service = None
    for line in open(path):
        m = re.match(r'^  ([a-z0-9-]+):\s*$', line)
        if m: service = m.group(1)
        if '\${' + key in line and service: out.add(service)
print(' '.join(sorted(out)))" "$key")
    # Where .env is still kept (this laptop), its line follows, so plain docker compose agrees with OpenBao.
    if [ -f .env ] && grep -q "^$key=" .env; then
      bao kv get -mount=hdw -field="$key" env | python3 -c "
import sys
key, value = sys.argv[1], sys.stdin.read().strip()
lines = open('.env').read().splitlines()
open('.env', 'w').write(''.join((f'{key}={value}' if l.startswith(key + '=') else l) + '\\n' for l in lines))" "$key"
      echo "updated $key in .env too"
    fi
    echo "rotated $key in OpenBao (the previous value stays as an earlier version); recreate what uses it:"
    echo "  scripts/bao.sh compose --profile <profiles> up -d --force-recreate $users"
    case "$key" in HDW_*_PASSWORD|WAREHOUSE_*) echo "  (a database login: migrate is among them, and sets the new password first)" ;; esac
    ;;
  test-ml-login)
    name=${2:?usage: scripts/bao.sh test-ml-login NAME}
    root
    child=$(bao token create -display-name="$name" -policy=hdw-ml-person -ttl=5m -use-limit=2 -field=token)
    creds=$(BAO_TOKEN=$child bao read -format=json database/creds/ml-person)
    user=$(echo "$creds" | python3 -c "import json,sys; print(json.load(sys.stdin)['data']['username'])")
    lease=$(echo "$creds" | python3 -c "import json,sys; print(json.load(sys.stdin)['lease_id'])")
    ttl=$(echo "$creds" | python3 -c "import json,sys; print(json.load(sys.stdin)['lease_duration'])")
    echo "issued $user for $ttl s"
    echo "$creds" | python3 -c "import json,sys; d=json.load(sys.stdin)['data']; print(d['password'])" | \
      $compose exec -T -e U="$user" warehouse sh -c 'read -r pw; PGPASSWORD=$pw psql -h localhost -U "$U" -d hdw -tAc "select current_user, (select count(*) from ml.readmission_features)"'
    bao lease revoke "$lease" >/dev/null
    left=$($compose exec -T warehouse psql -U postgres -d hdw -tAc "SELECT count(*) FROM pg_roles WHERE rolname = '$user'")
    echo "revoked: the login is $( [ "$left" = 0 ] && echo gone || echo STILL THERE)"
    ;;
  *) sed -n '2,20p' "$0"; exit 1 ;;
esac
