#!/bin/sh
# End-to-end change-capture check: inserts, updates and deletes one clearly marked test row (vendor code V-CDC-TEST) in
# the demo source and waits for each change to reach the warehouse's staging table through Debezium and Kafka.
# The row only ever reaches staging (no build runs during the check), and the delete removes it again.
#   scripts/cdc-check.sh            (core and pipeline profiles running)
set -eu
cd "$(dirname "$0")/.."
export DOCKER_CONTEXT="${DOCKER_CONTEXT:-default}"
src() { docker compose exec -T source-ehr psql -U postgres -d source -v ON_ERROR_STOP=1 -At -c "$1"; }
stg() { docker compose exec -T warehouse psql -U postgres -d hdw -At -c "$1"; }
wait_for() {  # description, SQL on staging, expected output
  i=0
  while [ "$(stg "$2")" != "$3" ]; do
    i=$((i + 1)); [ "$i" -gt 60 ] && { echo "FAIL  $1: not in staging after 120 s"; exit 1; }
    sleep 2
  done
  echo "PASS  $1 (about $((i * 2)) s)"
}
key="V-CDC-TEST"
src "DELETE FROM erp.vendors WHERE vendor_code = '$key'" >/dev/null
wait_for "clean start" "SELECT count(*) FROM staging.erp_vendors WHERE vendor_code = '$key'" "0"
src "INSERT INTO erp.vendors (vendor_code, name, country) VALUES ('$key', 'CDC check (temporary)', 'XX')" >/dev/null
wait_for "insert reaches staging" "SELECT name FROM staging.erp_vendors WHERE vendor_code = '$key'" "CDC check (temporary)"
src "UPDATE erp.vendors SET name = 'CDC check (updated)' WHERE vendor_code = '$key'" >/dev/null
wait_for "update reaches staging" "SELECT name FROM staging.erp_vendors WHERE vendor_code = '$key'" "CDC check (updated)"
src "DELETE FROM erp.vendors WHERE vendor_code = '$key'" >/dev/null
wait_for "delete reaches staging" "SELECT count(*) FROM staging.erp_vendors WHERE vendor_code = '$key'" "0"
echo "cdc-check: insert, update and delete all arrived"
