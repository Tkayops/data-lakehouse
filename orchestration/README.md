# Orchestration (Airflow 3)

Airflow runs in the `orchestration` profile (`compose/orchestration.yml`) as a single
`airflow standalone` container built from `airflow/Dockerfile` (Airflow 3.3.2 plus dbt-postgres in
its own virtualenv, plus requests). Its metadata lives in the `airflow` database on meta-db.

```sh
COMPOSE_PROFILES=core,pipeline,orchestration docker compose up -d --build
```

UI: http://localhost:8082, user `admin`, password `AIRFLOW_ADMIN_PASSWORD` from `.env`
(`scripts/init-env.sh`). If that variable is empty, Airflow generates a password and prints it in
the container log on first start. DAGs are paused when first loaded; unpause them in the UI.

## DAGs (`airflow/dags/hdw_warehouse.py`)

| DAG | Schedule | Does |
|---|---|---|
| `hdw_warehouse_build` | every 15 min, no catch-up, one run at a time | 1. fails unless every Kafka Connect connector and all its tasks are `RUNNING` (`http://connect:8083/connectors?expand=status`); 2. `dbt build --project-dir /opt/hdw/dbt --profiles-dir /opt/hdw/dbt --target prod`; 3. writes one row to `audit.pipeline_run` (also when 1 or 2 failed) and then fails the run if they did |
| `hdw_reconcile_nightly` | 02:00 `HDW_SCHEDULE_TZ` (default UTC) | counts rows in `ehr.patients`, `ehr.admissions`, `ehr.visits`, `billing.claims`, `billing.invoices`, `erp.purchase_orders` on the source and in their `staging.*` mirrors, writes one `audit.dq_result` row per pair, fails if any pair differs by more than 0.5 % |

The dbt project (`pipeline/dbt`) is mounted read-only at `/opt/hdw/dbt`; dbt writes `target/` and
`logs/` to `/tmp/hdw-dbt` inside the container. `profiles.yml` reads `DBT_HOST`, `DBT_PORT`,
`DBT_USER`, `DBT_PASSWORD`, which compose sets (login `hdw_dbt`).

| Variable | Meaning |
|---|---|
| `HDW_WAREHOUSE_DSN` | warehouse URI; default `postgresql://hdw_dbt:${HDW_DBT_PASSWORD}@warehouse:5432/hdw` (needs INSERT on `audit.pipeline_run` / `audit.dq_result`, SELECT on `staging.*`) |
| `HDW_SOURCE_DSN` | source database URI; dev default `postgresql://debezium:${DEBEZIUM_PASSWORD}@source-ehr:5432/source` (use a dedicated read-only login outside dev) |
| `HDW_DBT_PASSWORD` | password of `hdw_dbt` (same variable `db/migrate.sh` uses) |
| `AIRFLOW_ADMIN_PASSWORD` | UI password of `admin` (SimpleAuthManager, dev only) |
| `AIRFLOW_DB_PASSWORD`, `AIRFLOW_FERNET_KEY`, `AIRFLOW_API_SECRET_KEY`, `AIRFLOW_JWT_SECRET` | Airflow's own secrets (DEV ONLY defaults in compose; `scripts/init-env.sh` does not generate the last three yet) |

Passwords embedded in a URI must be URL-safe or percent-encoded.

## Production changes

- Do not use `airflow standalone`: run api-server, scheduler, dag-processor and triggerer separately
  (Helm chart on Kubernetes) with the Celery or Kubernetes executor.
- Replace SimpleAuthManager with the Keycloak auth manager (`apache-airflow-providers-keycloak`) or
  FAB with OIDC, mapped to the `data_engineer` realm role.
- Set a Fernet key, API secret key and JWT secret from a secret store; keep DSNs in a secrets backend
  instead of plain environment variables.
- Bake DAGs and the dbt project into versioned images instead of bind mounts; pin dbt in the dbt
  project's `require-dbt-version`.
- Alert on failures of both DAGs (an unhealthy connector or a reconciliation gap is a data incident).
