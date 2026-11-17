"""HDW ML monitoring DAG (pilot week 3).

hdw_ml_drift_weekly    Mondays at 03:00
    Runs ml/monitoring/drift.py: drift of every feature and of the score against the model's training stays, and
    accuracy overall and by age band, sex and facility against its test stays, logged to the MLflow experiment
    readmission-30d-monitoring. The run fails when the report raises an alert (30% or more of the columns drift, or
    AUROC falls 0.10 below the model's test AUROC), so the alert shows in Airflow.

    Reads the ML zone as hdw_ml (de-identified, read-only) and MLflow as `monitor`. Needs the ml profile running.
    Its libraries live in /opt/monitor-venv (Evidently needs pandas 2; Airflow has its own pins).
"""
from __future__ import annotations

import os
from datetime import timedelta

import pendulum
from airflow.providers.standard.operators.bash import BashOperator
from airflow.sdk import dag

SCHEDULE_TZ = os.environ.get("HDW_SCHEDULE_TZ", "UTC")


@dag(
    dag_id="hdw_ml_drift_weekly",
    description="Drift and subgroup accuracy report for the readmission model (Evidently), logged to MLflow",
    schedule="0 3 * * 1",
    start_date=pendulum.datetime(2026, 1, 1, tz=SCHEDULE_TZ),
    catchup=False,
    max_active_runs=1,
    dagrun_timeout=timedelta(hours=1),
    default_args={"owner": "hdw", "retries": 1, "retry_delay": timedelta(minutes=10)},
    tags=["hdw", "ml", "monitoring"],
    doc_md=__doc__,
)
def hdw_ml_drift_weekly():
    BashOperator(
        task_id="drift_report",
        bash_command="/opt/monitor-venv/bin/python /opt/hdw/ml/monitoring/drift.py",
        env={"MLFLOW_TRACKING_URI": "http://mlflow:5000", "MLFLOW_TRACKING_USERNAME": "monitor",
             "MLFLOW_TRACKING_PASSWORD": os.environ.get("MLFLOW_MONITOR_PASSWORD", ""),
             "HDW_ML_LIB": "/opt/hdw/ml/lib", "PGAPPNAME": "airflow:ml-drift", "DRIFT_FAIL_ON_ALERT": "1",
             "MLFLOW_DISABLE_TELEMETRY": "true", "EVIDENTLY_DISABLE_TELEMETRY": "1", "DO_NOT_TRACK": "true",
             "MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD": "false"},
        append_env=True,
        execution_timeout=timedelta(minutes=45),
    )


hdw_ml_drift_weekly()
