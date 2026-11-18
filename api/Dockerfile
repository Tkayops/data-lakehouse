FROM python:3.12-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /srv
COPY requirements.txt requirements-dev.txt ./
ARG DEV=false
RUN pip install --no-cache-dir -r requirements.txt && if [ "$DEV" = "true" ]; then pip install --no-cache-dir -r requirements-dev.txt; fi
COPY app ./app
COPY tests ./tests
RUN useradd --system --uid 10001 api && mkdir -p /exports && chown api /exports
USER api
EXPOSE 8000
ENV PROMETHEUS_MULTIPROC_DIR=/tmp/prom
CMD ["sh", "-c", "rm -rf /tmp/prom && mkdir -p /tmp/prom && exec uvicorn app.main:app --host 0.0.0.0 --port 8000 --workers 2 --proxy-headers --no-server-header"]
