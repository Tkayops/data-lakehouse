"""HDW exchange DAG (phase 3).

hdw_exchange_refresh    every hour at minute 30
    Runs exchange/load.py: reads the Data API as the partner and brings the HAPI FHIR exchange server in line with
    what that partner may see now. New consents add records; a withdrawn consent or a new sensitivity label removes
    them within the hour. Needs the exchange profile running (compose/exchange.yml). Starts paused, like every DAG:
        docker compose exec airflow airflow dags unpause hdw_exchange_refresh
"""
from __future__ import annotations

from datetime import timedelta

import os

import pendulum
from airflow.providers.standard.operators.bash import BashOperator
from airflow.sdk import dag

SCHEDULE_TZ = os.environ.get("HDW_SCHEDULE_TZ", "UTC")


@dag(
    dag_id="hdw_exchange_refresh",
    description="Refresh the FHIR exchange server with what the partner may see through the Data API",
    schedule="30 * * * *",
    start_date=pendulum.datetime(2026, 1, 1, tz=SCHEDULE_TZ),
    catchup=False,
    max_active_runs=1,
    dagrun_timeout=timedelta(minutes=50),
    default_args={"owner": "hdw", "retries": 1, "retry_delay": timedelta(minutes=5)},
    tags=["hdw", "exchange", "fhir"],
    doc_md=__doc__,
)
def hdw_exchange_refresh():
    BashOperator(task_id="exchange_load", bash_command="python /opt/hdw/exchange/load.py",
                 execution_timeout=timedelta(minutes=45))


hdw_exchange_refresh()
