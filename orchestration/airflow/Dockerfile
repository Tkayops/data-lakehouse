# Airflow 3 image for the HDW orchestration profile.
# Adds dbt-postgres (in its own virtualenv, so dbt's pins never fight Airflow's) and requests.
ARG AIRFLOW_IMAGE=apache/airflow:3.3.2-python3.12
FROM ${AIRFLOW_IMAGE}

ARG DBT_POSTGRES_VERSION=1.11.0

USER root
# The base image sets PIP_USER=true for the airflow user; a venv install must not use --user.
RUN PIP_USER=false python -m venv /opt/dbt-venv \
 && PIP_USER=false /opt/dbt-venv/bin/pip install --no-cache-dir --upgrade pip \
 && PIP_USER=false /opt/dbt-venv/bin/pip install --no-cache-dir "dbt-postgres==${DBT_POSTGRES_VERSION}" \
 && ln -s /opt/dbt-venv/bin/dbt /usr/local/bin/dbt \
 && dbt --version

USER airflow
# Pin apache-airflow to the image's own version so pip never up/downgrades Airflow itself.
RUN pip install --no-cache-dir "apache-airflow==${AIRFLOW_VERSION}" requests
