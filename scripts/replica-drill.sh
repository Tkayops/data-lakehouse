#!/bin/sh
# Failover drill for the standby replica (profile replica), without touching the warehouse or the live standby:
#   1. the standby is streaming, and how far behind it is;
#   2. a marker written to the warehouse reaches the standby (and how fast);
#   3. a copy of the standby, taken while it is briefly stopped, is promoted in a throwaway container: it must come up
#      as a writable primary holding the marker and the same number of patients. The copy archives no WAL and never
#      connects to the warehouse, so the backups and the live standby are unaffected. Then it is deleted.
# The result goes to audit.pipeline_run (pipeline replica_drill). The real failover steps are in the README.
#
#   scripts/replica-drill.sh            needs: docker compose --profile core --profile replica up -d
set -eu
cd "$(dirname "$0")/.."
compose="docker compose --profile core --profile replica"
primary() { $compose exec -T warehouse psql -U postgres -d hdw -v ON_ERROR_STOP=1 -tAc "$1"; }
standby() { $compose exec -T warehouse-replica psql -U postgres -d hdw -v ON_ERROR_STOP=1 -tAc "$1"; }
drill_vol=hdw-replica-drill-$$
drill=hdw-replica-drill-$$
cleanup() { docker rm -f "$drill" >/dev/null 2>&1 || true; docker volume rm "$drill_vol" >/dev/null 2>&1 || true; }
trap cleanup EXIT
run_id="replica_drill:$(date -u +%Y%m%dT%H%M%SZ)"
record() {  # status, details json
  primary "INSERT INTO audit.pipeline_run (run_id, pipeline, started_at, finished_at, status, details)
           VALUES ('$run_id', 'replica_drill', now(), now(), '$1', '$2'::jsonb)
           ON CONFLICT (run_id) DO UPDATE SET finished_at = now(), status = EXCLUDED.status, details = EXCLUDED.details" >/dev/null
}
fail() { echo "replica-drill: FAIL $1"; record failed "{\"step\": \"$1\"}"; exit 1; }

# 1. Streaming.
state=$(primary "SELECT state || ' ' || round(coalesce(extract(epoch FROM replay_lag), 0)::numeric, 2) FROM pg_stat_replication WHERE application_name = 'warehouse-replica'")
[ -n "$state" ] || fail "no standby is connected (start it: docker compose --profile core --profile replica up -d)"
echo "1. standby: $state s behind"
[ "${state%% *}" = streaming ] || fail "standby is not streaming ($state)"

# 2. A marker reaches the standby.
record running '{}'
t0=$(date +%s%N)
for i in $(seq 1 100); do
  [ "$(standby "SELECT count(*) FROM audit.pipeline_run WHERE run_id = '$run_id'")" = 1 ] && break
  sleep 0.1
done
[ "$(standby "SELECT count(*) FROM audit.pipeline_run WHERE run_id = '$run_id'")" = 1 ] || fail "the marker did not reach the standby in 10 s"
ms=$(( ($(date +%s%N) - t0) / 1000000 ))
echo "2. a change written to the warehouse was on the standby after ${ms} ms"

# 3. Promote a copy.
patients=$(primary "SELECT count(*) FROM core.patient")
container=$($compose ps -q warehouse-replica)
volume=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql"}}{{.Name}}{{end}}{{end}}' "$container")
image=$(docker inspect -f '{{.Config.Image}}' "$container")
docker stop -t 30 "$container" >/dev/null
docker volume create "$drill_vol" >/dev/null
docker run --rm -v "$volume:/from:ro" -v "$drill_vol:/to" --entrypoint sh "$image" -c 'cp -a /from/. /to/'
docker start "$container" >/dev/null
echo "3. copied the standby's data (the standby was stopped for the copy and is streaming again)"
docker run -d --name "$drill" --network none -v "$drill_vol:/var/lib/postgresql" -e POSTGRES_PASSWORD=unused \
  --entrypoint docker-entrypoint.sh "$image" postgres -c hba_file=/etc/hdw/pg_hba.conf -c archive_mode=off \
  -c primary_conninfo= -c primary_slot_name= -c shared_preload_libraries=pg_stat_statements,pgaudit >/dev/null
for i in $(seq 1 60); do docker exec "$drill" pg_isready -U postgres -d hdw >/dev/null 2>&1 && break; sleep 1; done
in_drill() { docker exec "$drill" psql -U postgres -d hdw -v ON_ERROR_STOP=1 -tAc "$1"; }
[ "$(in_drill 'SELECT pg_is_in_recovery()')" = t ] || fail "the copy did not start as a standby"
t0=$(date +%s%N)
in_drill "SELECT pg_promote(wait => true, wait_seconds => 60)" >/dev/null
promote_ms=$(( ($(date +%s%N) - t0) / 1000000 ))
[ "$(in_drill 'SELECT pg_is_in_recovery()')" = f ] || fail "the copy did not leave recovery"
in_drill "CREATE TABLE public.drill_write (x int); INSERT INTO public.drill_write VALUES (1); DROP TABLE public.drill_write" >/dev/null \
  || fail "the promoted copy does not accept writes"
[ "$(in_drill "SELECT count(*) FROM audit.pipeline_run WHERE run_id = '$run_id'")" = 1 ] || fail "the promoted copy lacks the marker"
copy_patients=$(in_drill "SELECT count(*) FROM core.patient")
[ "$copy_patients" = "$patients" ] || fail "patients: copy $copy_patients, warehouse $patients"
echo "   promoted in ${promote_ms} ms; it accepts writes and holds the marker and all $patients patients"

record success "{\"replay_ms\": $ms, \"promote_ms\": $promote_ms, \"patients\": $patients}"
echo "replica-drill: PASS (recorded in audit.pipeline_run as $run_id)"
