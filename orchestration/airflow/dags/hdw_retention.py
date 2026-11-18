"""HDW retention DAG (checklist 2.8).

hdw_retention_daily    04:00 (HDW_SCHEDULE_TZ, default UTC)
    Runs governance.apply_retention() in the warehouse (db/migrations/023_retention.sql): deletes access-log months,
    publish records, pipeline runs and data-quality results older than their period in governance.retention_policy,
    and creates the monthly partitions for the year ahead. What it deleted is recorded in audit.pipeline_run
    (pipeline hdw_retention_daily); a failed run is recorded too, then fails the DAG run.

    The raw archive and the backups have their own enforcers (the archiver and the backup sidecar), reading the same
    table.
"""
from __future__ import annotations

import json
import os
from datetime import datetime, timedelta, timezone

import pendulum
from airflow.sdk import dag, get_current_context, task

SCHEDULE_TZ = os.environ.get("HDW_SCHEDULE_TZ", "UTC")


@dag(
    dag_id="hdw_retention_daily",
    description="Delete what is older than its retention period (governance.retention_policy)",
    schedule="0 4 * * *",
    start_date=pendulum.datetime(2026, 1, 1, tz=SCHEDULE_TZ),
    catchup=False,
    max_active_runs=1,
    dagrun_timeout=timedelta(hours=1),
    default_args={"owner": "hdw", "retries": 1, "retry_delay": timedelta(minutes=10)},
    tags=["hdw", "governance", "retention"],
    doc_md=__doc__,
)
def hdw_retention_daily():
    @task(execution_timeout=timedelta(minutes=30))
    def apply_retention() -> dict:
        import psycopg2

        run = get_current_context()["dag_run"]
        started = datetime.now(timezone.utc)
        conn = psycopg2.connect(os.environ["HDW_WAREHOUSE_DSN"], connect_timeout=10, application_name="airflow:retention")
        conn.autocommit = False
        status, result = "success", None
        try:
            with conn.cursor() as cur:
                cur.execute("SELECT governance.apply_retention()")
                result = cur.fetchone()[0]
                # Housekeeping for migration 024: cached openings of sealed values no longer in staging.
                cur.execute("SELECT governance.prune_sealed_cache()")
                result["governance.sealed_cache"] = {"rows_deleted": cur.fetchone()[0]}
            conn.commit()
        except Exception as e:  # recorded below, then re-raised
            conn.rollback()
            status, result = "failed", {"error": str(e)[:500]}
        with conn.cursor() as cur:
            cur.execute(
                "INSERT INTO audit.pipeline_run (run_id, pipeline, started_at, finished_at, status, details)"
                " VALUES (%s, 'hdw_retention_daily', %s, now(), %s, %s::jsonb)"
                " ON CONFLICT (run_id) DO UPDATE SET finished_at = EXCLUDED.finished_at, status = EXCLUDED.status,"
                " details = EXCLUDED.details",
                (f"airflow:hdw_retention_daily:{run.run_id}", started, status, json.dumps(result)))
        conn.commit()
        conn.close()
        if status != "success":
            raise RuntimeError(f"retention failed: {result['error']}")
        return result

    apply_retention()


hdw_retention_daily()
