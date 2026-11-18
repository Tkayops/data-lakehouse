# MLflow tracking server and model registry. Metadata in meta-db (PostgreSQL), artifacts in object storage
# (bucket hdw-mlflow), served through the tracking server so clients never hold storage keys.
FROM python:3.12-slim
# No usage telemetry leaves the platform.
ENV PYTHONUNBUFFERED=1 MLFLOW_DISABLE_TELEMETRY=true DO_NOT_TRACK=true GIT_PYTHON_REFRESH=quiet
ARG MLFLOW_VERSION=3.17.2
RUN pip install --no-cache-dir "mlflow[auth]==${MLFLOW_VERSION}" "psycopg2-binary==2.9.13" "boto3==1.43.118" "PyJWT[crypto]==2.15.1" \
 && useradd --system --uid 10001 --home-dir /tmp mlflow
COPY entrypoint.sh /usr/local/bin/mlflow-entrypoint
COPY bootstrap_users.py hdw_auth.py /usr/local/lib/hdw/
ENV PYTHONPATH=/usr/local/lib/hdw
USER mlflow
EXPOSE 5000
ENTRYPOINT ["/usr/local/bin/mlflow-entrypoint"]
