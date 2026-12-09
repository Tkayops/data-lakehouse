#!/bin/sh
# Applies db/migrations/*.sql in order, each once, each in its own transaction.
# Then gives the service roles their login passwords from the environment.
# Runs inside the postgres image (psql available). Connection comes from PGHOST/PGUSER/PGPASSWORD/PGDATABASE.
set -eu
# National IDs are encrypted with HDW_COLUMN_KEY (migration 022); compose passes it in PGOPTIONS.
: "${HDW_COLUMN_KEY:?is not set: run scripts/init-env.sh, which adds it to .env}"

psql -v ON_ERROR_STOP=1 -q -c "CREATE TABLE IF NOT EXISTS public.schema_migration (version text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())"

for f in /db/migrations/*.sql; do
  v=$(basename "$f")
  if [ "$(psql -tAc "SELECT 1 FROM public.schema_migration WHERE version = '$v'")" = "1" ]; then
    continue
  fi
  echo "applying $v"
  psql -v ON_ERROR_STOP=1 -q --single-transaction -f "$f" -c "RESET ROLE" \
       -c "INSERT INTO public.schema_migration (version) VALUES ('$v')"
done

set_login() {
  # $1 role, $2 password. Uses psql variables so the password is quoted safely.
  psql -v ON_ERROR_STOP=1 -q -v role="$1" -v pw="$2" <<'SQL'
SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', :'role', :'pw') \gexec
SQL
}

set_login hdw_loader  "${HDW_LOADER_PASSWORD:?}"
set_login hdw_api     "${HDW_API_PASSWORD:?}"
set_login hdw_bi      "${HDW_BI_PASSWORD:?}"
set_login hdw_ml      "${HDW_ML_PASSWORD:?}"
set_login hdw_auditor "${HDW_AUDITOR_PASSWORD:?}"
set_login hdw_monitor "${HDW_MONITOR_PASSWORD:?}"
set_login hdw_archiver "${HDW_ARCHIVER_PASSWORD:?}"
set_login hdw_replicator "${HDW_REPLICATOR_PASSWORD:?run scripts/init-env.sh, which adds it}"
set_login hdw_ocr "${HDW_OCR_PASSWORD:?run scripts/init-env.sh, which adds it}"
set_login hdw_nifi "${HDW_NIFI_PASSWORD:?run scripts/init-env.sh, which adds it}"
# Held-back rows login for Superset (migration 050): optional, so nothing breaks where it is not set.
[ -z "${HDW_HELDBACK_PASSWORD:-}" ] || set_login hdw_heldback "$HDW_HELDBACK_PASSWORD"

# dbt logs in as hdw_dbt and switches to hdw_owner, so everything it builds is owned by hdw_owner.
psql -v ON_ERROR_STOP=1 -q -v pw="${HDW_DBT_PASSWORD:?}" <<'SQL'
SELECT 'CREATE ROLE hdw_dbt LOGIN IN ROLE hdw_owner' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hdw_dbt') \gexec
SELECT format('ALTER ROLE hdw_dbt WITH LOGIN PASSWORD %L', :'pw') \gexec
SQL

# Research-ID key: set once. Changing it would change every research ID, so it is never overwritten.
psql -v ON_ERROR_STOP=1 -q -v key="${HDW_RESEARCH_KEY:?}" <<'SQL'
INSERT INTO governance.secret (name, value) VALUES ('research_key', :'key') ON CONFLICT (name) DO NOTHING;
SQL

# Column key pair (migration 024): made once. Staging and the raw archive seal national IDs with its public half;
# its private half is stored encrypted with HDW_COLUMN_KEY (this session has it, in PGOPTIONS). The keys reach the
# database through COPY, so they are in no statement and so not in the pgAudit log.
if [ "$(psql -tAc "SELECT count(*) FROM governance.column_keypair")" = "0" ]; then
  work=$(mktemp -d)
  export GNUPGHOME="$work/gnupg"
  mkdir -m 700 "$GNUPGHOME"
  printf '%s\n' "Key-Type: RSA" "Key-Length: 3072" "Key-Usage: sign" "Subkey-Type: RSA" "Subkey-Length: 3072" \
    "Subkey-Usage: encrypt" "Name-Real: HDW column key" "Expire-Date: 0" "%no-protection" "%commit" \
    | gpg --batch --quiet --gen-key 2>/dev/null
  { gpg --batch --quiet --armor --export | base64 -w0; printf '\t'
    gpg --batch --quiet --armor --export-secret-keys | base64 -w0; printf '\n'; } > "$work/keys.tsv"
  psql -v ON_ERROR_STOP=1 -q -c "CREATE TEMP TABLE k (pub text, priv text)" \
       -c "\\copy k FROM '$work/keys.tsv'" \
       -c "INSERT INTO governance.column_keypair (id, public_key, private_key)
           SELECT 1, convert_from(decode(pub, 'base64'), 'UTF8'), governance.protect(convert_from(decode(priv, 'base64'), 'UTF8'))
             FROM k ON CONFLICT (id) DO NOTHING"
  gpgconf --kill gpg-agent 2>/dev/null || true
  rm -rf "${work:?}"
  unset GNUPGHOME
  echo "column key pair created"
fi
# Seal what the staging tables already hold, and put the sealing trigger on them.
echo "sealed $(psql -tAc "SELECT governance.install_sealing()") staging rows"

echo "migrations complete"
