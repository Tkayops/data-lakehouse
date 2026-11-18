#!/bin/sh
# The backend URI carries a password: mlflow reads it from MLFLOW_BACKEND_STORE_URI, so it never appears in
# the process list.
#
# Sign-in: MLflow's basic-auth app. Users and their permissions live in their own database (mlflow_auth on
# meta-db); every user reads everything by default, and write rights are granted per experiment and model by
# bootstrap_users.py (service mlflow-init). The admin password comes from MLFLOW_AUTH_ADMIN_PASSWORD.
# People sign in with Keycloak through oauth2-proxy (service mlflow-proxy); hdw_auth.py verifies their token and
# falls back to basic auth for jobs and notebooks.
set -eu
umask 077
mkdir -p /tmp/mlflow-auth
cat > /tmp/mlflow-auth/basic_auth.ini <<INI
[mlflow]
default_permission = READ
database_uri = ${MLFLOW_AUTH_DATABASE_URI:?MLFLOW_AUTH_DATABASE_URI is required}
admin_username = admin
authorization_function = hdw_auth:authenticate
grant_default_workspace_access = false
INI
export MLFLOW_AUTH_CONFIG_PATH=/tmp/mlflow-auth/basic_auth.ini
exec mlflow server \
  --app-name basic-auth \
  --host 0.0.0.0 --port 5000 --workers 1 \
  --artifacts-destination s3://hdw-mlflow/artifacts \
  --serve-artifacts \
  --allowed-hosts "mlflow,mlflow:5000,localhost,localhost:5000,127.0.0.1,127.0.0.1:5000" \
  "$@"
