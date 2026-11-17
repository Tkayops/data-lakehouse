# Airflow 3 image for the HDW orchestration profile.
# Adds dbt-postgres (in its own virtualenv, so dbt's pins never fight Airflow's) and requests, and the weekly drift
# job's libraries in a second virtualenv (/opt/monitor-venv, from ml/monitoring/requirements.txt: Evidently needs
# pandas 2, Airflow has its own pins).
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

COPY --from=monitoring requirements.txt /tmp/monitor-requirements.txt
RUN PIP_USER=false python -m venv /opt/monitor-venv \
 && PIP_USER=false /opt/monitor-venv/bin/pip install --no-cache-dir -r /tmp/monitor-requirements.txt \
 && /opt/monitor-venv/bin/python -c "import evidently.presets, sklearn, mlflow; print('monitor venv ok')"

USER airflow
# Pin apache-airflow to the image's own version so pip never up/downgrades Airflow itself.
RUN pip install --no-cache-dir "apache-airflow==${AIRFLOW_VERSION}" requests
