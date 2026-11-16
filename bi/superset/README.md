# BI (Apache Superset)

Superset 6.1 runs in the `bi` profile (`compose/bi.yml`), built from `Dockerfile` (the official lean
image plus the Postgres driver and Authlib). This directory is mounted at `/app/pythonpath`.

```sh
COMPOSE_PROFILES=core,identity,bi docker compose up -d --build
```

Open http://localhost:8088 and sign in with Keycloak. On every start the container runs
`superset db upgrade`, `superset init` and `bootstrap.py` before the web server.

| File | Purpose |
|---|---|
| `superset_config.py` | metadata DB on meta-db, cache and results backend on Valkey (`redis://valkey:6379/1`), Keycloak login, feature flags |
| `bootstrap.py` | creates the `hdw_*` roles; registers the mart connection when `HDW_BI_PASSWORD` is set |
| `Dockerfile` | adds `psycopg2-binary` and `Authlib` to `apache/superset:6.1.0` |

## The warehouse connection must use `hdw_bi`

Superset connects to the warehouse **only** as the `hdw_bi` login. The database grants `hdw_bi`
`USAGE` on the `mart` schema and `SELECT` on its views, and nothing else, so every chart, dataset
and SQL Lab query is limited to de-identified aggregates even for Superset admins. Never connect
Superset as `hdw_owner`, `hdw_dbt`, `hdw_api` or any login that can read patient-level schemas.

- With `HDW_BI_PASSWORD` set (the same variable `db/migrate.sh` uses), `bootstrap.py` registers
  **HDW mart** = `postgresql+psycopg2://hdw_bi:***@warehouse:5432/hdw` with DML and file upload off.
- Otherwise add it in *Settings → Database Connections* with that URI, and choose `mart` as the
  schema for datasets.

## Login and roles

Keycloak client `superset` (confidential, PKCE S256). Its userinfo response carries the user's realm
roles in `realm_roles`; `AUTH_ROLES_SYNC_AT_LOGIN` re-applies the mapping on every login, so change
access in Keycloak, not in Superset. Users with none of these realm roles cannot sign in.

| Keycloak realm role | Superset roles |
|---|---|
| `executive` | `Gamma`, `hdw_executive` |
| `finance_analyst` | `Gamma`, `hdw_finance` |
| `sales_analyst` | `Gamma`, `hdw_sales` |
| `procurement_officer` | `Gamma`, `hdw_procurement` |
| `data_engineer` | `Admin` |

`Gamma` gives the dashboard and chart UI without data. Grant each `hdw_*` role its datasets
(*Settings → List Roles*) and, with `DASHBOARD_RBAC` on, assign dashboards to those roles.
`GLOBAL_ASYNC_QUERIES` stays off because this profile has no Celery workers.

| Variable | Meaning |
|---|---|
| `SUPERSET_SECRET_KEY` | Flask secret key (signs sessions, encrypts stored DB passwords) |
| `SUPERSET_DB_PASSWORD` | Superset's login on meta-db |
| `SUPERSET_OAUTH_CLIENT_SECRET` | `superset` client secret (shared with Keycloak's realm import) |
| `HDW_BI_PASSWORD` | optional, registers the mart connection |

## Production changes

- Serve over HTTPS: `SUPERSET_SESSION_COOKIE_SECURE=true`, `SUPERSET_ENABLE_PROXY_FIX=true` behind
  the proxy, and the Keycloak public URL on HTTPS.
- Secrets from a secret store. Rotating `SECRET_KEY` needs `superset re-encrypt-secrets`.
- Run `db upgrade`/`init`/bootstrap as a one-off job, several web replicas, and Celery workers if
  you enable async queries, alerts or reports (then configure `GLOBAL_ASYNC_QUERIES_JWT_SECRET`).
- Review whether `data_engineer → Admin` is acceptable; a dedicated `superset_admin` realm role is
  stricter.
- Superset logout does not end the Keycloak session; log out of Keycloak too on shared machines.
