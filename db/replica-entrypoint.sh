#!/bin/sh
# Standby replica (service warehouse-replica, profile replica). On first start it copies the warehouse with
# pg_basebackup over the replication protocol, as hdw_replicator, creating the replication slot hdw_replica so the
# warehouse keeps the WAL the standby still needs; then it runs as a hot standby (read-only), streaming every change.
# TLS is used when certificates are mounted, as on the warehouse. The password comes from HDW_REPLICATOR_PASSWORD.
set -eu
: "${HDW_REPLICATOR_PASSWORD:?run scripts/init-env.sh, which adds it}"
export PGDATA=${PGDATA:-/var/lib/postgresql/18/docker}
if [ ! -s "$PGDATA/PG_VERSION" ]; then
  echo "replica: copying the warehouse (pg_basebackup)"
  mkdir -p "$PGDATA"
  chown postgres:postgres "$PGDATA"
  chmod 700 "$PGDATA"
  pass=$(mktemp)
  printf 'warehouse:5432:replication:hdw_replicator:%s\n' "$HDW_REPLICATOR_PASSWORD" > "$pass"
  chown postgres "$pass"
  chmod 600 "$pass"
  # The slot survives a rebuild of the standby: create it only when the warehouse does not have it yet.
  slot=$(PGPASSFILE=$pass gosu postgres psql "host=warehouse user=hdw_replicator replication=true" -tA \
         -c "READ_REPLICATION_SLOT hdw_replica" | cut -d'|' -f1)
  create=""
  [ "$slot" = "physical" ] || create="--create-slot"
  PGPASSFILE=$pass gosu postgres pg_basebackup -h warehouse -U hdw_replicator -D "$PGDATA" -X stream -R \
    --slot=hdw_replica $create --checkpoint=fast --progress --verbose
  # pg_basebackup -R writes primary_conninfo with the password file's contents left out: give it the file to read.
  install -o postgres -m 600 "$pass" "$PGDATA/.pgpass_replica"
  rm -f "$pass"
  echo "primary_conninfo = 'host=warehouse port=5432 user=hdw_replicator passfile=$PGDATA/.pgpass_replica application_name=warehouse-replica sslmode=prefer'" \
    >> "$PGDATA/postgresql.auto.conf"
  echo "replica: copy done, starting as a standby"
fi
exec hdw-entrypoint.sh "$@"
