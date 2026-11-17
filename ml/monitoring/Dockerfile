# Drift and accuracy monitoring job for the readmission model (compose/ml.yml, service ml-drift).
FROM python:3.12-slim
# No usage telemetry leaves the platform.
ENV PYTHONUNBUFFERED=1 MLFLOW_DISABLE_TELEMETRY=true EVIDENTLY_DISABLE_TELEMETRY=1 DO_NOT_TRACK=true GIT_PYTHON_REFRESH=quiet
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt \
 && python -c "import evidently.presets, pandas, sklearn; print('evidently', evidently.__version__, 'pandas', pandas.__version__)"
