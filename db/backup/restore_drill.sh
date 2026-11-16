#!/bin/sh
# Restore drill: rebuilds the warehouse from object storage (latest base backup + archived WAL) in a throwaway
# data directory, starts it, compares row counts with the live warehouse, and records the result.
set -eu
DEST=${HDW_BACKUP_DEST:-s3://hdw-backups/warehouse}
SERVER=${HDW_BACKUP_SERVER:-warehouse}
PGDATA=/tmp/restore/pgdata
TABLES="core.patient clinical_inpatient.admission clinical_outpatient.visit claims.claim finance.invoice sales.sales_order procurement.purchase_order audit.dq_result"
START=$(date -u +%Y-%m-%dT%H:%M:%SZ)

mkdir -p "$PGDATA" && chmod 700 "$PGDATA"
echo "restore: fetching latest base backup"
barman-cloud-restore --endpoint-url "$HDW_S3_ENDPOINT" "$DEST" "$SERVER" latest "$PGDATA"
cat >> "$PGDATA/postgresql.auto.conf" <<CONF
restore_command = 'barman-cloud-wal-restore --endpoint-url $HDW_S3_ENDPOINT $DEST $SERVER %f %p'
recovery_target_action = 'promote'
archive_mode = 'off'
port = 5499
CONF
touch "$PGDATA/recovery.signal"
echo "restore: replaying archived WAL"
pg_ctl -D "$PGDATA" -l /tmp/restore/pg.log -w -t 600 start
until [ "$(psql -h /var/run/postgresql -p 5499 -d hdw -tAc 'SELECT NOT pg_is_in_recovery()' 2>/dev/null)" = "t" ]; do sleep 2; done

STATUS=success
DETAILS=""
for t in $TABLES; do
  restored=$(psql -h /var/run/postgresql -p 5499 -d hdw -tAc "SELECT count(*) FROM $t")
  live=$(psql -h warehouse -U postgres -d hdw -tAc "SELECT count(*) FROM $t")
  printf "  %-32s restored %8s   live %8s\n" "$t" "$restored" "$live"
  [ "$restored" = "$live" ] || STATUS=mismatch
  DETAILS="$DETAILS\"$t\": [$restored, $live],"
done
pg_ctl -D "$PGDATA" -m fast stop >/dev/null
psql -q -h warehouse -U postgres -d hdw -v start="$START" -v status="$STATUS" -v details="{${DETAILS%,}}" <<'SQL'
INSERT INTO audit.pipeline_run (run_id, pipeline, started_at, finished_at, status, details)
VALUES ('restore_drill:' || :'start', 'restore_drill', :'start', now(), :'status', :'details'::jsonb);
SQL
echo "restore drill: $STATUS"
[ "$STATUS" = success ]
