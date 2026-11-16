#!/bin/sh
# The backend URI carries a password: mlflow reads it from MLFLOW_BACKEND_STORE_URI, so it never appears in
# the process list.
set -eu
exec mlflow server \
  --host 0.0.0.0 --port 5000 --workers 1 \
  --artifacts-destination s3://hdw-mlflow/artifacts \
  --serve-artifacts \
  --allowed-hosts "mlflow,mlflow:5000,localhost,localhost:5000,127.0.0.1,127.0.0.1:5000" \
  "$@"
