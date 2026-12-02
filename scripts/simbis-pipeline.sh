#!/bin/bash
# Runs the whole SIMBIS pipeline ON THE SERVER, detached, so nothing depends on your laptop or SSH session:
#   [restore dump] -> check -> load into staging -> warm the sealed-ID cache -> dbt build
# Each step logs to ~/simbis_pipeline.log and the state to ~/simbis_pipeline.status. Steps that already finished
# are skipped on a re-run (delete ~/simbis_pipeline.done.d/<step> to force one again).
#
#   scripts/simbis-pipeline.sh start [--restore /path/dump.sql[.gz]] [--since YYYY-MM-DD] [--dbt-only]
#                                    --dbt-only skips restore/load/cache-warm (staging is already loaded)
#   scripts/simbis-pipeline.sh status        what step it is on, and the last log lines
#   scripts/simbis-pipeline.sh log           follow the log (Ctrl+C leaves it running)
#   scripts/simbis-pipeline.sh stop          stop it
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
LOG="$HOME/simbis_pipeline.log"; STATUS="$HOME/simbis_pipeline.status"; DONE="$HOME/simbis_pipeline.done.d"; PIDF="$HOME/simbis_pipeline.pid"

# docker needs the docker group; this server's login shell isn't in it, so wrap with sg when needed.
if docker ps >/dev/null 2>&1; then D() { "$@"; }; else D() { sg docker -c "$(printf '%q ' "$@")"; }; fi
say() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
state() { echo "$1" > "$STATUS"; say "== $1"; }
step() {  # step NAME CMD...   (skips if done, stops the pipeline on failure)
  local name="$1"; shift
  [ -f "$DONE/$name" ] && { say "skip $name (already done)"; return 0; }
  state "running: $name"
  if "$@" >>"$LOG" 2>&1; then touch "$DONE/$name"; say "ok: $name"; else
    state "FAILED: $name (see $LOG)"; exit 1; fi
}

run() {
  mkdir -p "$DONE"; : > "$STATUS"
  [ -s "$LOG" ] && mv "$LOG" "$LOG.$(date +%Y%m%d-%H%M%S)"   # keep the previous run's log, start a clean one
  local restore="" since="" dbt_only=0
  while [ $# -gt 0 ]; do case "$1" in --restore) restore="$2"; shift 2;; --since) since="$2"; shift 2;; --dbt-only) dbt_only=1; shift;; *) shift;; esac; done
  say "pipeline started (restore=${restore:-none} since=${since:-all})"
  if [ "$dbt_only" = 0 ]; then
  [ -n "$restore" ] && step restore D scripts/simbis-load.sh restore "$restore"
  step build_loader  D docker compose --profile core --profile simbis build simbis-load
  step check         D docker compose --profile core --profile simbis run --rm simbis-load --check
  # the load is idempotent (upserts), so always re-run it when started again
  rm -f "$DONE/load"
  step load          D docker compose --profile core --profile simbis run --rm simbis-load ${since:+--since "$since"}
  step warm_cache    D scripts/warm-sealed-cache.sh 6 200
  fi
  rm -f "$DONE/dbt"
  step dbt           D docker compose --profile core --profile tools run --rm dbt build
  state "DONE: all steps finished"
}

case "${1:-}" in
  start)
    shift
    if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then echo "already running (pid $(cat "$PIDF")); use: $0 status"; exit 1; fi
    if D docker ps --format '{{.Names}}' | grep -q '^hdw-dbt-run'; then echo "a dbt run is already active; stop it first (docker stop <name>)"; exit 1; fi
    setsid nohup "$ROOT/scripts/simbis-pipeline.sh" _run "$@" >/dev/null 2>&1 < /dev/null &
    echo $! > "$PIDF"
    echo "started (pid $!). Check with: scripts/simbis-pipeline.sh status"
    ;;
  _run) shift; run "$@" ;;
  status)
    echo "state: $(cat "$STATUS" 2>/dev/null || echo 'not started')"
    [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null && echo "process: running (pid $(cat "$PIDF"))" || echo "process: not running"
    echo "-- last log lines --"; tail -n 8 "$LOG" 2>/dev/null
    ;;
  log) tail -n 40 -f "$LOG" ;;
  stop)
    [ -f "$PIDF" ] && kill -- "-$(cat "$PIDF")" 2>/dev/null || true
    for c in $(D docker ps --format '{{.Names}}' | grep -E '^hdw-(dbt|simbis-load)-run'); do D docker stop "$c"; done
    echo "stopped" ;;
  *) echo "usage: $0 {start [--restore DUMP] [--since DATE]|status|log|stop}"; exit 1 ;;
esac
