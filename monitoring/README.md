# Monitoring

Prometheus, Grafana and two exporters, in the compose profile `monitoring` (`compose/monitoring.yml`).

| Path | What it is |
|---|---|
| `prometheus/prometheus.yml` | Scrape targets: Prometheus, Data API (`api:8000/metrics`), postgres-exporter, sql-exporter, kafka-exporter. Every 30 s. |
| `prometheus/rules/hdw.rules.yml` | Alert rules (below). `hdw.rules.test.yml` holds their unit tests. |
| `sql-exporter/` | The custom `hdw_*` SQL metrics (sql_exporter), run as the read-only login `hdw_monitor`. |
| `alertmanager/start.sh` | Alertmanager: emails every alert (`HDW_ALERT_*` in `.env`). |
| `grafana/provisioning/` | Datasource (uid `hdw-prometheus`) and the dashboard provider (folder "HDW"). |
| `grafana/dashboards/hdw-operations.json` | The "HDW Operations" dashboard. |

| Service | Image | Host port |
|---|---|---|
| prometheus | prom/prometheus:v3.15.1 (15-day retention) | 9090 |
| grafana | grafana/grafana:12.4.14 | 3000 |
| postgres-exporter | prometheuscommunity/postgres-exporter:v0.20.1 | — (internal 9187) |
| sql-exporter | burningalchemist/sql_exporter:0.24.12 | — (internal 9399) |
| alertmanager | prom/alertmanager:v0.34.2 | 9093 |
| mailpit (laptop only) | axllent/mailpit:v1.33.0 | 8025 |
| kafka-exporter | danielqsj/kafka-exporter:v1.11.0 | — (internal 9308) |

Host ports bind to `${HDW_BIND_ADDR:-127.0.0.1}`. Memory limits add up to about 1.1 GB (Prometheus and Grafana 512 MB each, the exporters 64 MB each). Actual use is usually well below that.

## Start it

`.env` needs `GRAFANA_ADMIN_PASSWORD` and `HDW_MONITOR_PASSWORD`. `scripts/init-env.sh` generates both. If your `.env` was created before they were added, append them yourself and re-run the migration so the `hdw_monitor` login gets its password:

```bash
gen() { python3 -c "import secrets; print(secrets.token_urlsafe(24))"; }
printf 'HDW_MONITOR_PASSWORD=%s\nGRAFANA_ADMIN_PASSWORD=%s\n' "$(gen)" "$(gen)" >> .env
docker compose --profile core run --rm migrate
```

Then start the stack with the profile (`core` is what is being watched; `pipeline` adds the Kafka Connect sinks):

```bash
docker compose --profile core --profile pipeline --profile monitoring up -d
```

The Grafana admin password is applied only the first time Grafana creates its database (volume `grafana-data`). To change it later, run `docker compose exec grafana grafana cli admin reset-admin-password '<new>'`.

## Where to look

- **Grafana:** http://localhost:3000. Sign in as `admin` with `GRAFANA_ADMIN_PASSWORD`. The home page is **HDW Operations** (folder HDW), with these rows:
  - Service health: scrape targets up/down, `pg_up`, Kafka brokers, and the alerts firing now.
  - API: request rate, error rate, p95 latency, policy allow/deny rate, and requests refused because OPA or the audit log was unavailable.
  - Pipeline: last publish age, last backup age, data-quality failures, Kafka consumer lag.
  - Compliance: audit events by outcome, break-glass uses, access denials.
  - Data volume: estimated rows in key tables.

  Anonymous access and sign-up are off. The dashboard is provisioned from this repo: edit the JSON here, because changes made in the UI cannot be saved. Grafana re-reads the file every 60 s.
- **Prometheus:** http://localhost:9090/alerts shows alert states, and http://localhost:9090/targets shows scrape health. Prometheus has no login, so keep it bound to localhost.
- **Raw exporter output** (not published on the host): `docker compose exec prometheus wget -qO- http://sql-exporter:9399/metrics | grep '^hdw_'`

## Metrics

Custom SQL metrics come from sql_exporter (`sql-exporter/hdw.collector.yml`; postgres-exporter dropped custom queries after 0.17). They report only counts and ages, never row contents. The connection string comes from the environment, never a file or the command line.

| Metric | Source |
|---|---|
| `hdw_last_publish_age_seconds` | now() − max(`recorded_at`) in `audit.provenance` where activity = 'publish'. `+Inf` if there has never been a publish. |
| `hdw_last_backup_age_seconds` | now() − max(`finished_at`) in `audit.pipeline_run` where pipeline = 'backup' and status = 'success'. `+Inf` if there has never been a backup. |
| `hdw_dq_failures_24h` | Rows in `audit.dq_result` with status <> 'pass' in the last 24 h. |
| `hdw_audit_events_15m{outcome}` | `audit.audit_event` rows in the last 15 min for outcome = success, denied and error (each always present, 0 if none). |
| `hdw_break_glass_15m` | `audit.audit_event` rows in the last 15 min whose `alerts` contain `break_glass`. |
| `hdw_replica_lag_seconds{standby}` | `pg_stat_replication.replay_lag` per connected standby (profile `replica`). |
| `hdw_replication_slot_retained_bytes{slot}` | WAL the warehouse keeps for a replication slot whose standby is not connected; 0 while it is. |
| `hdw_table_rows{table}` | `pg_stat_user_tables.n_live_tup` for core.patient, clinical_inpatient.admission, clinical_outpatient.visit, claims.claim and finance.invoice. This is PostgreSQL's estimate, not an exact count. |

The Data API exposes `hdw_api_requests_total{route,method,status}`, `hdw_api_request_seconds{route}` (histogram), `hdw_policy_decisions_total{allowed}`, `hdw_policy_errors_total` and `hdw_audit_failures_total`. `route` is the route template (for example `/fhir/Encounter/{id}`), so patient IDs never become label values.

The 15-minute audit counts scan the current month's `audit.audit_event` partition (cached for 60 s). If audit volume grows large, an index on `audit.audit_event (recorded_at)` keeps them cheap.

## Alerts and what to do first

Severity `critical` means act now. `warning` means act today. The `component` label (warehouse, api, pipeline, compliance, monitoring) is there so alerts can be routed to the right team. SQL below runs as the read-only `hdw_auditor` login: `docker compose exec -it warehouse psql "postgresql://hdw_auditor@127.0.0.1/hdw"` (password `HDW_AUDITOR_PASSWORD`).

| Alert | Severity | Means | First step |
|---|---|---|---|
| WarehouseDown | critical | postgres-exporter cannot connect to the warehouse (1 min). | `docker compose ps warehouse`, `docker compose logs --tail 100 warehouse` (start-up) and `scripts/warehouse-log.sh 200` (the server log: crash, disk full, too many connections). If the warehouse is fine, check `docker compose logs postgres-exporter`: "password authentication failed" means `HDW_MONITOR_PASSWORD` changed, so re-run `migrate`. |
| DataApiDown | critical | Prometheus cannot reach `api:8000` (2 min). | `docker compose ps api` and `docker compose logs --tail 100 api`. The API waits for migrate, valkey, kafka and opa, so check those too. |
| ApiErrorRate | warning | More than 5% of requests returned 5xx over 5 min. | Find the route on the API row of the dashboard, then check `docker compose logs api`. 503s usually come with PolicyEngineErrors, AuditWriteFailures or WarehouseDown, so fix that alert first. |
| ApiLatencyHigh | warning | p95 latency is above 1 s over 5 min. | Find the slow route in the per-route p95 panel. Look for slow statements with `scripts/warehouse-log.sh 500` (statements over 1 s are logged), then check OPA and Valkey. |
| PolicyEngineErrors | critical | OPA did not answer. The API fails closed, so every affected request was refused. | `docker compose ps opa` and `docker compose logs opa`. After a policy change, run `opa test policy/`. Restart OPA once the policy loads. |
| AuditWriteFailures | critical | Audit events could not be written to Kafka. Those requests were refused with no data returned. | `docker compose ps kafka` and `docker compose logs --tail 100 kafka` (broker down, disk full, topic `hdw.audit.events` missing). Requests keep failing until Kafka accepts writes. |
| PipelineStale | warning | No dbt publish for more than 30 min (the build runs every 15 min). | Check the last `hdw_warehouse_build` run in Airflow (http://localhost:8082) or `SELECT * FROM audit.pipeline_run ORDER BY started_at DESC LIMIT 5`. Then check connectors: `curl -s 'localhost:8083/connectors?expand=status'`. |
| BackupStale | warning | No successful backup in 26 h. `+Inf` means a backup has never been recorded. | `docker compose logs --tail 50 backup` and the newest `audit.pipeline_run` row where pipeline = 'backup' (its `details`). Check that `objectstore` is healthy. `docker compose restart backup` takes a backup at start. |
| DataQualityFailures | warning | A data-quality check did not pass in the last 24 h. | `SELECT check_name, status, details FROM audit.dq_result WHERE status <> 'pass' AND checked_at > now() - interval '24 hours'`. Usually a stopped or failed CDC connector. Fix it, then re-run `hdw_reconcile_nightly`. |
| KafkaConsumerLag | warning | A sink is more than 10,000 messages behind (10 min). | `curl -s localhost:8083/connectors/sink-staging/status` (or `sink-audit`). If a task is FAILED, read its trace and restart it (`POST /connectors/<name>/tasks/0/restart`). Check the warehouse for locks or slow writes. |
| ReplicaLagging | warning | The standby is more than 5 min behind (10 min). | `docker compose --profile replica logs --tail 50 warehouse-replica`; on the warehouse, `SELECT * FROM pg_stat_replication`. Usually a slow disk or network, or a long query on the standby holding replay back. |
| ReplicationSlotInactive | warning | The standby has been disconnected for 30 min and the warehouse keeps WAL for it. | Start it (`docker compose --profile core --profile replica up -d warehouse-replica`). If it is gone for good, drop the slot so the disk does not fill: `SELECT pg_drop_replication_slot('hdw_replica')`, and rebuild the standby later. |
| BreakGlassUsed | warning | A clinician used emergency access (ETREAT) to override a consent denial. | Compliance reviews each use: `SELECT recorded_at, subject_id, patient_id, purpose, reasons FROM audit.audit_event WHERE alerts LIKE '%break_glass%' AND recorded_at > now() - interval '1 day'`. Confirm the emergency was documented. |
| ManyAccessDenials | warning | More than 50 denied requests in 15 min. | `SELECT subject_id, client_ip, count(*) FROM audit.audit_event WHERE outcome = 'denied' AND recorded_at > now() - interval '15 minutes' GROUP BY 1, 2 ORDER BY 3 DESC`. If it is one user or IP, tell security and consider disabling the account in Keycloak. If it is many users, suspect a recent policy or role change. |
| MonitoringGap | warning | An exporter is down, or a warehouse metric query fails, for 10 min. The alerts above may be silent. | Check http://localhost:9090/targets and `docker compose logs sql-exporter` (or postgres-exporter): "permission denied" means a grant from migration `010_monitoring_role.sql` is missing. If kafka-exporter keeps restarting, Kafka is unreachable. |

## Not included (production steps)

- **Alertmanager routing** (email, Slack, pager) is not part of this stack. Alerts show only in Prometheus and on the dashboard. In production, add Alertmanager, routing on `severity` and `component` (for example compliance alerts to the compliance officer, critical alerts to on-call), and point Prometheus at it with an `alerting:` block.
- TLS and authentication in front of Prometheus and Grafana (use Keycloak OIDC for Grafana), and long-term metric storage beyond 15 days.

## Changing rules or the dashboard

```bash
# from the repo root
docker run --rm -v "$PWD/monitoring/prometheus:/etc/prometheus:ro" --entrypoint promtool prom/prometheus:v3.5.0 check config /etc/prometheus/prometheus.yml
docker run --rm -v "$PWD/monitoring/prometheus:/etc/prometheus:ro" --entrypoint promtool prom/prometheus:v3.5.0 check rules /etc/prometheus/rules/hdw.rules.yml
docker run --rm -v "$PWD/monitoring/prometheus:/etc/prometheus:ro" --entrypoint promtool prom/prometheus:v3.5.0 test rules /etc/prometheus/rules/hdw.rules.test.yml
docker compose kill -s SIGHUP prometheus     # reload rules and config without a restart
```
