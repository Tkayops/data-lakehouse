#!/usr/bin/env bash
# Pre-warm governance.sealed_cache for the SIMBIS patient master, in parallel and in small committed batches.
#
# Why: mpi.sync() and the dbt models open every sealed national ID / member number with
# governance.sealed_to_protected(), which does an RSA private-key decrypt per value on a cache miss. On a first
# load of hundreds of thousands of patients that is hours on one core, all inside one uncommitted transaction.
# Warming the (persistent) cache here makes those calls cheap lookups. Safe to re-run: it only fills misses.
#
#   sg docker -c "scripts/warm-sealed-cache.sh [jobs=6] [chunks=200]"      (run from the repo root or anywhere)
#
# Reads HDW_COLUMN_KEY from .env into a private temp file (never printed, never on a command line).
set -euo pipefail
cd "$(dirname "$0")/.."
JOBS="${1:-6}"
CHUNKS="${2:-200}"
CONTAINER="${HDW_WAREHOUSE_CONTAINER:-hdw-warehouse-1}"

KEY="$(grep -E '^HDW_COLUMN_KEY=' .env | head -1 | cut -d= -f2-)"
[ -n "$KEY" ] || { echo "warm-sealed-cache: HDW_COLUMN_KEY is not in .env" >&2; exit 1; }
ENVFILE="$(mktemp)"
trap 'shred -u "$ENVFILE" 2>/dev/null || rm -f "$ENVFILE"' EXIT
chmod 600 "$ENVFILE"
printf 'PGOPTIONS=-c hdw.column_key=%s\n' "$KEY" > "$ENVFILE"
unset KEY

psql_run() { docker exec -i --env-file "$ENVFILE" "$CONTAINER" psql -U postgres -d hdw -X -qAt "$@"; }

before="$(psql_run -c "SELECT count(*) FROM governance.sealed_cache")"
echo "warm-sealed-cache: cache has $before entries; warming in $CHUNKS chunks, $JOBS at a time"

export -f psql_run
export ENVFILE CONTAINER CHUNKS
seq 0 $((CHUNKS - 1)) | xargs -P "$JOBS" -I{} bash -c '
  n=$(psql_run -c "
    SELECT count(governance.sealed_to_protected(v)) FROM (
      SELECT national_id AS v FROM staging.simbis_master_customer
       WHERE national_id LIKE '"'"'sealed1:%'"'"' AND (hashtext(customercode) & 2147483647) % $CHUNKS = {}
      UNION ALL
      SELECT member_no FROM staging.simbis_master_customer
       WHERE member_no LIKE '"'"'sealed1:%'"'"' AND (hashtext(customercode) & 2147483647) % $CHUNKS = {}
    ) t")
  echo "chunk {} done ($n values)"'

after="$(psql_run -c "SELECT count(*) FROM governance.sealed_cache")"
echo "warm-sealed-cache: done. cache entries: $before -> $after"
