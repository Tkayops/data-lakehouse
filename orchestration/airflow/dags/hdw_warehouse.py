"""HDW warehouse DAGs (Airflow 3).

hdw_warehouse_build    every 15 minutes
    1. check_debezium_connectors  every connector on Kafka Connect, and each of its tasks, is RUNNING
    2. dbt_build                  dbt build --target prod (write-audit-publish project in pipeline/dbt)
    3. record_pipeline_run        one row in audit.pipeline_run; runs even when 1 or 2 failed, then
                                  fails the DAG run if they did
    4. ml_features                dbt build --selector ml: rebuilds the de-identified ML zone (schema ml)
                                  from what step 2 just published. Runs only after a successful build;
                                  its failure fails the DAG run but never blocks or undoes a publish

hdw_reconcile_nightly  02:00 (HDW_SCHEDULE_TZ, default UTC)
    compare_row_counts            source table vs. its staging mirror, one mapped task per pair
    record_dq_results             rows in audit.dq_result; fails if any pair is off by > 0.5 %

Environment (set in compose/orchestration.yml):
    HDW_WAREHOUSE_DSN  libpq URI/DSN for the warehouse; the login needs INSERT on audit.pipeline_run
                       and audit.dq_result and SELECT on staging.*
    HDW_SOURCE_DSN     libpq URI/DSN for the source system database (read-only login is enough)
    HDW_CONNECT_URL    Kafka Connect REST base URL (default http://connect:8083)
    HDW_SCHEDULE_TZ    time zone for both schedules (default UTC)
"""

from __future__ import annotations

import json
import logging
import os
import re
from datetime import datetime, timedelta, timezone
from typing import Any

import pendulum
import requests
from airflow.providers.standard.operators.bash import BashOperator
from airflow.sdk import TriggerRule, dag, get_current_context, task
from airflow.sdk.exceptions import AirflowFailException

log = logging.getLogger(__name__)

SCHEDULE_TZ = os.environ.get("HDW_SCHEDULE_TZ", "UTC")
START_DATE = pendulum.datetime(2026, 1, 1, tz=SCHEDULE_TZ)
CONNECT_URL = os.environ.get("HDW_CONNECT_URL", "http://connect:8083").rstrip("/")

DBT_DIR = "/opt/hdw/dbt"
DBT_OK_MARKER = "HDW_DBT_BUILD_OK"

# Source table -> staging mirror written by the Debezium JDBC sink.
# The demo source keeps each system in its own schema (ehr, billing, erp, lis); the sink names the
# mirror <schema>_<table> in the staging schema.
RECONCILE_PAIRS: dict[str, str] = {
    "ehr.patients": "staging.ehr_patients",
    "ehr.admissions": "staging.ehr_admissions",
    "ehr.visits": "staging.ehr_visits",
    "billing.claims": "staging.billing_claims",
    "billing.invoices": "staging.billing_invoices",
    "erp.purchase_orders": "staging.erp_purchase_orders",
    "lis.orders": "staging.lis_orders",
    "lis.results": "staging.lis_results",
}
# Optional SQL predicates applied to the staging side only, for example to skip rows the sink
# keeps as soft deletes: {"staging.ehr_patients": "NOT coalesce(__deleted::boolean, false)"}.
TARGET_ROW_FILTERS: dict[str, str] = {}
MAX_MISMATCH_PCT = 0.5

_QUALIFIED_NAME = re.compile(r"^[a-z_][a-z0-9_]*\.[a-z_][a-z0-9_]*$")


# --------------------------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------------------------
def _require_env(name: str) -> str:
    value = os.environ.get(name, "").strip()
    if not value:
        raise AirflowFailException(f"environment variable {name} is not set")
    return value


def _connect(dsn: str):
    """Open a DB-API connection with psycopg 3 if installed, otherwise psycopg2.

    Both accept a postgresql:// URI or a key=value DSN and use %s placeholders.
    """
    try:
        import psycopg  # type: ignore[import-not-found]

        return psycopg.connect(dsn, connect_timeout=10, application_name="hdw-airflow")
    except ImportError:
        import psycopg2

        return psycopg2.connect(dsn, connect_timeout=10, application_name="hdw-airflow")


def _quote_table(qualified: str) -> str:
    if not _QUALIFIED_NAME.match(qualified):
        raise ValueError(f"unsafe table name: {qualified!r}")
    schema, table = qualified.split(".")
    return f'"{schema}"."{table}"'


def _count_rows(dsn: str, qualified: str, where: str | None = None) -> int:
    sql = f"SELECT count(*) FROM {_quote_table(qualified)}"
    if where:
        sql += f" WHERE {where}"
    conn = _connect(dsn)
    try:
        with conn.cursor() as cur:
            cur.execute("SET TRANSACTION READ ONLY")
            cur.execute(sql)
            (count,) = cur.fetchone()
        conn.rollback()
        return int(count)
    finally:
        conn.close()


def _utcnow() -> datetime:
    return datetime.now(timezone.utc)


DEFAULT_ARGS: dict[str, Any] = {
    "owner": "data-platform",
    "depends_on_past": False,
    "retries": 1,
    "retry_delay": timedelta(minutes=2),
}


# --------------------------------------------------------------------------------------------
# hdw_warehouse_build
# --------------------------------------------------------------------------------------------
@dag(
    dag_id="hdw_warehouse_build",
    description="Check CDC connectors, run dbt build (prod), record the run in audit.pipeline_run",
    schedule="*/15 * * * *",
    start_date=START_DATE,
    catchup=False,
    max_active_runs=1,
    dagrun_timeout=timedelta(minutes=60),
    default_args=DEFAULT_ARGS,
    tags=["hdw", "dbt", "cdc"],
    doc_md=__doc__,
)
def hdw_warehouse_build():
    @task(retries=2, retry_delay=timedelta(minutes=1), execution_timeout=timedelta(minutes=2))
    def check_debezium_connectors() -> dict[str, Any]:
        resp = requests.get(f"{CONNECT_URL}/connectors", params={"expand": "status"}, timeout=10)
        resp.raise_for_status()
        connectors = resp.json() or {}
        if not connectors:
            raise RuntimeError(f"no connectors registered at {CONNECT_URL}")

        summary: dict[str, Any] = {}
        unhealthy: list[str] = []
        for name, info in sorted(connectors.items()):
            status = (info or {}).get("status") or {}
            connector_state = (status.get("connector") or {}).get("state")
            task_states = [t.get("state") for t in status.get("tasks") or []]
            summary[name] = {"connector": connector_state, "tasks": task_states}
            if connector_state != "RUNNING" or not task_states or any(s != "RUNNING" for s in task_states):
                unhealthy.append(f"{name} (connector={connector_state}, tasks={task_states or 'none'})")

        if unhealthy:
            raise RuntimeError("connectors not RUNNING: " + "; ".join(unhealthy))
        log.info("all %d connectors RUNNING", len(summary))
        return {"checked_at": _utcnow().isoformat(), "connectors": summary}

    dbt_build = BashOperator(
        task_id="dbt_build",
        bash_command=(
            # The column key reaches the warehouse as a connection setting; the rendered command shows only its name.
            'PGOPTIONS="-c hdw.column_key=$HDW_COLUMN_KEY" '
            f"dbt build --project-dir {DBT_DIR} --profiles-dir {DBT_DIR} --target prod"
            f" && echo {DBT_OK_MARKER}"
        ),
        # The project is mounted read-only; keep target/ and logs/ inside the container.
        env={
            "DBT_TARGET_PATH": "/tmp/hdw-dbt/target",
            "DBT_LOG_PATH": "/tmp/hdw-dbt/logs",
            "DBT_SEND_ANONYMOUS_USAGE_STATS": "false",
            "DBT_USE_COLORS": "false",
        },
        append_env=True,
        retries=0,
        execution_timeout=timedelta(minutes=45),
    )

    @task(trigger_rule=TriggerRule.ALL_DONE, retries=0, execution_timeout=timedelta(minutes=2))
    def record_pipeline_run(**context: Any) -> str:
        ti = context["ti"]
        dag_run = context["dag_run"]

        connectors = ti.xcom_pull(task_ids="check_debezium_connectors")
        dbt_marker = ti.xcom_pull(task_ids="dbt_build")
        if connectors is None:
            status, failed_step = "failed", "check_debezium_connectors"
        elif dbt_marker != DBT_OK_MARKER:
            status, failed_step = "failed", "dbt_build"
        else:
            status, failed_step = "success", None

        started_at = getattr(dag_run, "start_date", None) or _utcnow()
        finished_at = _utcnow()
        details = {
            "dag_id": dag_run.dag_id,
            "airflow_run_id": dag_run.run_id,
            "run_type": str(getattr(dag_run, "run_type", "")),
            "record_attempt": getattr(ti, "try_number", None),
            "dbt_target": "prod",
            "failed_step": failed_step,
            "connectors": (connectors or {}).get("connectors"),
        }

        # run_id is the table's primary key, so make it unique across pipelines; a cleared and
        # re-run DAG run updates its own row.
        run_id = f"airflow:{dag_run.dag_id}:{dag_run.run_id}"
        conn = _connect(_require_env("HDW_WAREHOUSE_DSN"))
        try:
            with conn.cursor() as cur:
                cur.execute(
                    "INSERT INTO audit.pipeline_run"
                    " (run_id, pipeline, started_at, finished_at, status, details)"
                    " VALUES (%s, %s, %s, %s, %s, %s::jsonb)"
                    " ON CONFLICT (run_id) DO UPDATE SET"
                    " pipeline = EXCLUDED.pipeline, started_at = EXCLUDED.started_at,"
                    " finished_at = EXCLUDED.finished_at, status = EXCLUDED.status, details = EXCLUDED.details",
                    (run_id, "hdw_warehouse_build", started_at, finished_at, status, json.dumps(details)),
                )
            conn.commit()
        finally:
            conn.close()

        if status != "success":
            raise AirflowFailException(f"pipeline run failed at {failed_step}; recorded in audit.pipeline_run")
        return status

    ml_features = BashOperator(
        task_id="ml_features",
        bash_command=f"dbt build --project-dir {DBT_DIR} --profiles-dir {DBT_DIR} --target prod --selector ml",
        env={
            "DBT_TARGET_PATH": "/tmp/hdw-dbt/target-ml",
            "DBT_LOG_PATH": "/tmp/hdw-dbt/logs",
            "DBT_SEND_ANONYMOUS_USAGE_STATS": "false",
            "DBT_USE_COLORS": "false",
        },
        append_env=True,
        retries=1,
        execution_timeout=timedelta(minutes=15),
    )

    connectors = check_debezium_connectors()
    recorded = record_pipeline_run()
    connectors >> dbt_build >> recorded
    dbt_build >> ml_features


hdw_warehouse_build()


# --------------------------------------------------------------------------------------------
# hdw_reconcile_nightly
# --------------------------------------------------------------------------------------------
@dag(
    dag_id="hdw_reconcile_nightly",
    description="Row-count reconciliation of source tables vs. staging mirrors into audit.dq_result",
    schedule="0 2 * * *",
    start_date=START_DATE,
    catchup=False,
    max_active_runs=1,
    dagrun_timeout=timedelta(hours=2),
    default_args=DEFAULT_ARGS,
    tags=["hdw", "data-quality", "cdc"],
    doc_md=__doc__,
)
def hdw_reconcile_nightly():
    @task(map_index_template="{{ pair_label }}", retries=1, execution_timeout=timedelta(minutes=30))
    def compare_row_counts(pair: dict[str, str]) -> dict[str, Any]:
        source, target = pair["source"], pair["target"]
        get_current_context()["pair_label"] = f"{source} -> {target}"
        result: dict[str, Any] = {
            "check_name": f"row_count_reconcile:{source}->{target}",
            "source_table": source,
            "target_table": target,
            "threshold_pct": MAX_MISMATCH_PCT,
        }
        try:
            source_count = _count_rows(_require_env("HDW_SOURCE_DSN"), source)
            target_count = _count_rows(_require_env("HDW_WAREHOUSE_DSN"), target, TARGET_ROW_FILTERS.get(target))
        except Exception as exc:  # recorded as an 'error' result instead of aborting the batch
            log.exception("row count failed for %s -> %s", source, target)
            result.update(status="error", error=f"{type(exc).__name__}: {exc}"[:500])
            return result

        diff = abs(source_count - target_count)
        if source_count == 0:
            diff_pct = 0.0 if target_count == 0 else 100.0
        else:
            diff_pct = round(diff * 100.0 / source_count, 4)
        result.update(
            source_count=source_count,
            target_count=target_count,
            diff=diff,
            diff_pct=diff_pct,
            status="fail" if diff_pct > MAX_MISMATCH_PCT else "pass",
        )
        log.info("%s", result)
        return result

    @task(retries=0, execution_timeout=timedelta(minutes=5))
    def record_dq_results(results: list[dict[str, Any]]) -> dict[str, int]:
        results = list(results)
        checked_at = _utcnow()
        conn = _connect(_require_env("HDW_WAREHOUSE_DSN"))
        try:
            with conn.cursor() as cur:
                for r in results:
                    details = {k: v for k, v in r.items() if k not in ("check_name", "status")}
                    cur.execute(
                        "INSERT INTO audit.dq_result (check_name, checked_at, status, details)"
                        " VALUES (%s, %s, %s, %s::jsonb)",
                        (r["check_name"], checked_at, r["status"], json.dumps(details)),
                    )
            conn.commit()
        finally:
            conn.close()

        bad = [r for r in results if r["status"] != "pass"]
        if bad:
            lines = [
                f"{r['source_table']} -> {r['target_table']}: {r['status']}"
                + (f" ({r.get('diff_pct')}% of {r.get('source_count')} rows)" if r["status"] == "fail" else f" ({r.get('error')})")
                for r in bad
            ]
            raise AirflowFailException(
                f"{len(bad)} of {len(results)} reconciliation checks failed (threshold {MAX_MISMATCH_PCT}%): " + "; ".join(lines)
            )
        return {"checked": len(results), "failed": 0}

    pairs = [{"source": s, "target": t} for s, t in RECONCILE_PAIRS.items()]
    record_dq_results(compare_row_counts.expand(pair=pairs))


hdw_reconcile_nightly()
