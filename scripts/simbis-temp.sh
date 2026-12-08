#!/bin/bash
# TEMPORARY SIMBIS publishing (migration 045, docs/simbis-temporary.md). One switch decides whether the SIMBIS dump
# reaches live/mart; nothing else about the warehouse changes.
#
#   scripts/simbis-temp.sh status    the switch, the saved original views, and what the last build held back
#   scripts/simbis-temp.sh on        put the 045 staging views in place, switch SIMBIS on, then rebuild (detached,
#                                    via simbis-pipeline.sh --dbt-only)
#   scripts/simbis-temp.sh off       switch SIMBIS off, then rebuild: live/mart lose every SIMBIS row
#   scripts/simbis-temp.sh revert    "revert to original": off + put back the three staging views exactly as they
#                                    were before 045 + rebuild. Add --no-build to skip the rebuild.
#
# The rebuild runs detached; follow it with scripts/simbis-pipeline.sh status. Staging and the identity register
# keep their SIMBIS copies either way (they are never published); see the doc to purge them too.
set -euo pipefail
cd "$(dirname "$0")/.."
if docker ps >/dev/null 2>&1; then D() { "$@"; }; else D() { sg docker -c "$(printf '%q ' "$@")"; }; fi
psql_() { D docker compose exec -T warehouse psql -U postgres -d hdw -v ON_ERROR_STOP=1 -X -q "$@"; }
rebuild() {
  [ "${NO_BUILD:-0}" = 1 ] && { echo "rebuild skipped (--no-build): run scripts/simbis-pipeline.sh start --dbt-only"; return; }
  scripts/simbis-pipeline.sh start --dbt-only
  echo "rebuilding; follow with: scripts/simbis-pipeline.sh status"
}
set_switch() {
  psql_ -c "UPDATE governance.simbis_switch SET enabled = $1, changed_at = now(), changed_by = current_user WHERE id = 1"
  echo "SIMBIS switch: $(psql_ -tA -c 'SELECT CASE WHEN enabled THEN '"'on'"' ELSE '"'off'"' END FROM governance.simbis_switch')"
}

for a in "$@"; do [ "$a" = "--no-build" ] && NO_BUILD=1; done
case "${1:-}" in
  status)
    psql_ -P pager=off <<'SQL'
\echo '== switch'
SELECT CASE WHEN enabled THEN 'on' ELSE 'off' END AS simbis, changed_at, changed_by FROM governance.simbis_switch;
\echo '== original view definitions saved by 045 (used by revert)'
SELECT view_name, saved_at, length(definition) AS chars FROM governance.simbis_original_views ORDER BY 1;
\echo '== SIMBIS rows now in live (facility SMB-*)'
SELECT (SELECT count(*) FROM core.facility WHERE facility_id LIKE 'SMB-%') AS facilities,
       (SELECT count(*) FROM core.encounter WHERE encounter_id LIKE 'simbis:%') AS encounters;
\echo '== held back by the last build (build.simbis__held_back)'
SELECT reason, source_rows FROM build.simbis__held_back ORDER BY 1;
SQL
    ;;
  on)
    # Put the 045 view definitions back (they are the originals again after a revert), then switch on.
    psql_ <<'SQL'
BEGIN;
SET ROLE hdw_owner;
SELECT format('CREATE OR REPLACE VIEW %s AS %s', view_name, definition) FROM governance.simbis_temp_views \gexec
RESET ROLE;
COMMIT;
SQL
    set_switch true; rebuild ;;
  off) set_switch false; rebuild ;;
  revert)
    set_switch false
    # Put each saved view back. CREATE OR REPLACE keeps grants and dependants; the column lists are unchanged.
    psql_ <<'SQL'
BEGIN;
SET ROLE hdw_owner;
SELECT format('CREATE OR REPLACE VIEW %s AS %s', view_name, definition) FROM governance.simbis_original_views \gexec
RESET ROLE;
COMMIT;
SQL
    echo "staging views restored to their pre-045 definitions"
    rebuild
    echo "after the rebuild, check with: scripts/simbis-temp.sh status   (encounters should be 0)"
    ;;
  *) echo "usage: $0 {status|on|off|revert} [--no-build]"; exit 1 ;;
esac
