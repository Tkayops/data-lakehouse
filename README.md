# Data Lakehouse

A governed data lakehouse for clinical care (inpatient and outpatient), investigations (lab and imaging), pharmacy, finance, sales, claims and insurance, procurement, and hospital operations (assets, medical devices, beds, staffing, utilities). Every raw change is kept in Apache Iceberg tables on object storage; tested, curated tables are published to PostgreSQL 18. People reach the data only through a FHIR R4 API that checks policy on every request, through de-identified Superset dashboards, or, for data scientists, through a de-identified ML zone. Everything is open source.

**The repository ships with synthetic demo data only. Never load real patient data into a development setup.**

| Document | What it covers |
|---|---|
| [docs/Data-Lakehouse-Summary.pdf](docs/Data-Lakehouse-Summary.pdf) | Two-page summary |
| [docs/Data-Lakehouse-Documentation.pdf](docs/Data-Lakehouse-Documentation.pdf) | Full system documentation: architecture, policy, pipeline, API, operations, costs |
| [docs/CONTRACT.md](docs/CONTRACT.md) | Integration contract between components |
| [ml/README.md](ml/README.md) | The ML layer: training data, JupyterHub, MLflow, model approval |

## Start the warehouse

### What you need

- **Docker Engine with Docker Compose 2.24 or newer.** Check with `docker compose version`. On Windows, use Docker Desktop with WSL 2.
- **Memory:** 8 GB of RAM for the warehouse on its own (it uses about 1.5 GB); 16 GB to run every optional service as well. With Docker Desktop, give its VM at least 6 GB.
- **Disk:** about 6 GB for the warehouse's container images, about 20 GB with every optional service.
- **Python 3, curl and git** on the host. The setup script uses Python to generate random secrets.

The first start downloads and builds images, which takes 10 to 20 minutes depending on your connection. Later starts take about a minute.

### 1. Get the code and create your secrets

```bash
git clone https://github.com/Jiva-Technologies/data-lakehouse.git
cd data-lakehouse
scripts/init-env.sh
```

`init-env.sh` writes two git-ignored files with random secrets: `.env` (every password and key the services use) and `identity/keycloak/dev-users.env` (the Keycloak test users). Run it once. Never commit either file.

### 2. Start the warehouse

```bash
docker compose --profile core --profile pipeline up -d --build
```

This starts 10 services: the PostgreSQL warehouse, object storage, the backup service, Kafka, the policy engine (OPA), the cache (Valkey), the Data API, the demo source database, Kafka Connect with Debezium, and the raw-archive writer. A one-off `migrate` job also runs: it creates the schemas, tables, roles and row-level security, then exits.

Wait until everything is healthy, usually 2 to 5 minutes on the first start:

```bash
docker compose --profile core --profile pipeline ps
```

`warehouse`, `kafka`, `connect` and `api` should show `(healthy)`. `migrate` shows `Exited (0)`, which is expected.

### 3. Load the data

```bash
scripts/register-connectors.sh
sleep 60
docker compose --profile core --profile tools run --rm dbt build
```

1. `register-connectors.sh` creates the change-data-capture connectors. Debezium copies the demo source into the `staging` schema; give it about a minute.
2. `dbt build` builds every table, runs the data tests, and publishes all 52 tables in one transaction. It should end with `Publishing 52 tables in one transaction` and `Done. PASS=390 ... ERROR=0`. If it reports `PUBLISH SKIPPED` because staging is still filling, wait a minute and run it again.

### 4. Check that it works

```bash
curl -s http://localhost:8000/health
docker compose exec warehouse psql -U postgres -d hdw -c "select count(*) as patients from core.patient;"
```

The health check returns `{"status":"ok","database":true,"policy":true}`, and the count shows 2,000 patients.

To call the API, make a local test token (dev mode only). PyJWT is needed once, in a small virtual environment:

```bash
python3 -m venv .venv && .venv/bin/pip install -q pyjwt
TOKEN=$(.venv/bin/python scripts/dev_token.py clinician --facility F001 --clearance R)
curl -s -H "Authorization: Bearer $TOKEN" -H "X-Purpose-Of-Use: TREAT" \
  "http://localhost:8000/fhir/Encounter?class=IMP&_count=2"
```

Interactive API docs are at http://localhost:8000/docs.

To search clinical notes with the same token (phase 3), with highlighted snippets or as standard FHIR:

```bash
curl -s -H "Authorization: Bearer $TOKEN" -H "X-Purpose-Of-Use: TREAT" \
  "http://localhost:8000/api/v1/notes/search?q=malaria&_count=5"
```

```bash
curl -s -H "Authorization: Bearer $TOKEN" -H "X-Purpose-Of-Use: TREAT" \
  "http://localhost:8000/fhir/DocumentReference?_content=malaria&_count=5"
```

In dev mode the API accepts these local test tokens and Keycloak tokens; with `HDW_AUTH_MODE=oidc` only Keycloak tokens.

### 5. Keep it updating (optional)

To rebuild every 15 minutes and reconcile with the source every night, start Airflow and switch the two pipelines on (they start paused):

```bash
docker compose --profile core --profile pipeline --profile orchestration up -d
docker compose exec airflow airflow dags unpause hdw_warehouse_build
docker compose exec airflow airflow dags unpause hdw_reconcile_nightly
```

### Optional services

Add profiles to the `up` command to start more. Every address binds to `localhost` only. Passwords are in `.env`.

| Profile | Starts | Open | Sign in |
|---|---|---|---|
| `orchestration` | Airflow | http://localhost:8082 | `admin`, `AIRFLOW_ADMIN_PASSWORD` |
| `monitoring` | Prometheus, Grafana, exporters, Alertmanager (emails alerts), Mailpit (laptop mail catcher) | http://localhost:3000; alert emails at http://localhost:8025 | Grafana: `admin`, `GRAFANA_ADMIN_PASSWORD` |
| `identity` | Keycloak, APISIX gateway; `keycloak-sync` adds anything newer in `hdw-realm.json` to an existing realm | http://localhost:8080 (gateway on :9080) | `admin`, `KEYCLOAK_ADMIN_PASSWORD`; test users in `identity/keycloak/dev-users.env` |
| `bi` (needs `identity`) | Superset: Health Overview, Costs and Insurance, Clinical Services, Pharmacy, Operations | http://localhost:8088 | A Keycloak test user (`dev.data_engineer` is the Superset admin) |
| `ml` | MLflow (with sign-in), JupyterHub | http://localhost:5001 (people, Keycloak sign-in), http://localhost:5000 (jobs, basic auth), http://localhost:8888 | MLflow for people: a Keycloak user with the role `data_scientist` or `data_engineer`; `admin`, `MLFLOW_ADMIN_PASSWORD` on :5000. JupyterHub: `scientist`, `JUPYTERHUB_DEV_PASSWORD`, after `scripts/add-ml-user.sh scientist` once; or Keycloak with `HDW_JUPYTERHUB_AUTH_MODE=oidc` (role `data_scientist`) |
| `exchange` (needs `identity` for the gateway) | HAPI FHIR exchange server (no port of its own) | http://localhost:9080/exchange/fhir (through the gateway) | A Keycloak token with the role `partner` |
| `replica` | A hot standby of the warehouse, streaming every change (`scripts/replica-drill.sh` checks it can take over) | none (read-only, inside Docker) | |
| `audit-search` | OpenSearch and Fluent Bit: the API audit trail and the database session audit, searchable | `GET /api/v1/audit/search` on the API (auditors) | OpenSearch users in `.env` (`OPENSEARCH_*`) |
| `vault` | OpenBao: secrets, rotation, short-lived notebook logins (`scripts/bao.sh init` once, `scripts/bao.sh unseal` after each start) | https://localhost:8200 | root token in `.bao/init.json` (laptop only) |
| `nifi` (needs `core`, `pipeline`) | Apache NiFi: polls sources that cannot do change capture (the demo's old bed board) into `staging` and Kafka; `nifi-setup` builds the flow | https://localhost:8446/nifi | `admin`, `NIFI_ADMIN_PASSWORD` |

For example, everything except BI and identity:

```bash
docker compose --profile core --profile pipeline --profile orchestration --profile monitoring --profile ml up -d --build
```

Instead of repeating `--profile`, you can set `export COMPOSE_PROFILES=core,pipeline,orchestration` and run plain `docker compose up -d`.

### Real-data mode

Before real patient data reaches a server, start the stack in real-data mode. It adds `compose.realdata.yml`, after
a pre-flight check that refuses dev secrets, plain-HTTP addresses, missing alert mail settings or missing
certificates:

```bash
scripts/make-certs.sh                                            # or put the server's own certificate in certs/server/
scripts/realdata.sh --profile core --profile pipeline --profile identity up -d
```

What changes:
- **One entry point:** a TLS proxy (TLS 1.2+) is the only service with ports. Gateway :9443, Keycloak :8443,
  Superset :8444, JupyterHub :8889, Grafana :3443, MLflow :5443, Airflow :8483.
- **Keycloak:** every person must set up a one-time code, the `dev.*` users are deleted, and the password grant is off.
  The API and JupyterHub accept Keycloak sign-in only.
- **Alerts:** emailed to a real address (`HDW_ALERT_SMTP`, `HDW_ALERT_EMAIL_FROM`, `HDW_ALERT_EMAIL_TO` in `.env`).
- **Partner systems:** connect on :9445 with a client certificate from the partner CA (`scripts/partner-cert.sh issue
  ORG-ID`); the gateway refuses partner tokens anywhere else, or with another organisation's certificate.

In every mode, the warehouse accepts TLS (once `certs/server` exists) and pgAudit records direct database sessions
(`scripts/warehouse-log.sh`: the server log goes to files, a week of them). Check a server with `scripts/security-check.sh --realdata --live`. See
[docs/security-checklist.md](docs/security-checklist.md) for what remains: encrypted disks, server hardening, and the
process items.

### Stop, restart, reset

```bash
docker compose --profile core --profile pipeline stop      # stop; all data is kept
docker compose --profile core --profile pipeline up -d     # start again
docker compose --profile core --profile pipeline down      # remove the containers; data volumes are kept
docker compose --profile core --profile pipeline down -v   # delete everything, including all data
```

Use the same profiles you started with. Every long-running service restarts by itself after a reboot.

### If something goes wrong

| Symptom | What to do |
|---|---|
| `run scripts/init-env.sh first` | Step 1 was skipped, or `.env` is in another folder. Run `scripts/init-env.sh` in the repository root. |
| A container keeps restarting, or Docker Desktop crashes | Not enough memory. Give Docker more, or start fewer profiles. On Linux, the native engine (`DOCKER_CONTEXT=default`) uses less memory than Docker Desktop. |
| `register-connectors.sh` says Kafka Connect is not answering | Connect is still starting. Check `docker compose --profile core --profile pipeline ps connect` and try again when it is healthy. |
| `dbt build` ends with `PUBLISH SKIPPED` | A data test failed or staging is still loading; the live tables are unchanged. Wait a minute and re-run it, or read the failing test in the output. |
| `port is already allocated` | Another program uses that port (5433, 5434, 8000, 8083, 8181, 8333 and the optional ports above). Stop it, or change the port in the compose file. |
| The API answers `503` | The policy engine or Kafka is down, and the API fails closed by design. Check `docker compose ps` and restart that service. |

## What is in the repository

| Path | What it is |
|---|---|
| `db/migrations/` | Schemas, tables, foreign keys, roles, row-level security, dataset catalogue. Applied by `db/migrate.sh`. |
| `source-demo/` | A stand-in for your source systems, filled with fictional data: EHR (`ehr`), billing (`billing`), ERP (`erp`) and a laboratory information system (`lis`). `init/04` to `07` add the data from the planning whiteboard; each is safe to re-run. |
| `pipeline/connect/` | Debezium source and JDBC sink connectors (source → Kafka → `staging`, audit topic → `audit`). |
| `pipeline/dbt/` | Build models, 200+ data tests, write-audit-publish, de-identified `mart` views, the `ml` zone, patient history snapshot. |
| `pipeline/archiver/` | Raw archive: every change event from Kafka into the Apache Iceberg table `raw.cdc_events` on object storage. |
| `pipeline/nifi/` | NiFi image and `setup_flow.py`, which builds the polling flow through NiFi's REST API (migration 031). |
| `deploy/kubernetes/` | Kubernetes manifests for the core (operators: CloudNativePG, Strimzi, Keycloak, External Secrets), a production overlay and `validate.sh`. See [its README](deploy/kubernetes/README.md). |
| `pipeline/fhir-validation/` | HL7 FHIR validator (HAPI 7.0.2) run over a sample of every resource type the API serves. |
| `db/backup/` | Backup sidecar (Barman Cloud: WAL archiving and nightly base backups to object storage) and the restore drill. |
| `monitoring/` | Prometheus, 13 alert rules with unit tests, Grafana "HDW Operations" dashboard, exporters. |
| `policy/` | Open Policy Agent policies (Rego) and 104 tests: roles, purposes, SMART scopes, FHIR Consent, labels, masks. |
| `api/` | FastAPI Data API: FHIR R4 facade (17 resource types), governed datasets and KPIs (12 areas). Unit and integration tests in `api/tests/`. |
| `identity/`, `gateway/` | Keycloak realm (roles, SMART scopes, dev users) and APISIX gateway (standalone mode). |
| `orchestration/` | Airflow DAGs: build every 15 minutes (then the ML zone and OMOP), nightly source reconciliation, hourly refresh of the FHIR exchange server. |
| `pipeline/dbt/models/omop/` | Phase 3: the OMOP CDM 5.4 research model, de-identified. See [its README](pipeline/dbt/models/omop/README.md). |
| `exchange/` | Phase 3: `load.py` copies what a partner may see from the Data API into the HAPI FHIR exchange server. |
| `ml/` | Phase 2: JupyterHub, MLflow, the readmission model's training and approval scripts. See [ml/README.md](ml/README.md). |
| `bi/superset/` | Superset config, role bootstrap, and five dashboards over the `mart` views (`dashboards.py`). |
| `docs/` | The summary and full documentation (PDF, built by `docs/build_summary_pdf.py` and `docs/build_pdf.py`), schema map, architecture page. |
| `compose/` | Compose fragments for identity, orchestration, BI, monitoring, ML and exchange, included by `docker-compose.yml`. |

## Operations

```bash
docker compose --profile core --profile tools run --rm restore-drill    # rebuild from backups and compare with live
docker compose --profile core --profile tools run --rm fhir-validate    # FHIR R4 conformance of API output
docker compose --profile core --profile identity --profile exchange run --rm exchange-load # refresh the exchange server now (Airflow: hourly)
docker compose --profile identity run --rm keycloak-sync                # add new realm settings to a running Keycloak
docker compose exec superset python /app/pythonpath/check_charts.py     # run every Superset chart's query
scripts/cdc-check.sh                                                    # insert, update, delete a test row; each must reach staging
scripts/load-omop-vocab.sh /path/to/athena                              # load OMOP vocabularies, then dbt build --selector ml
scripts/add-exchange-partner.sh ORG-XYZ "Name"                          # a new exchange partner: client, secret, partition
scripts/remove-exchange-partner.sh ORG-XYZ                              # offboard one: partition purged, client deleted
scripts/add-ml-user.sh NAME                                             # a data scientist's own warehouse and MLflow logins
scripts/remove-ml-user.sh NAME                                          # offboard one (scripts/add-ml-user.sh --list: who has them)
docker exec hdw-airflow-1 airflow dags trigger hdw_retention_daily      # apply retention now (it runs daily at 04:00)
scripts/warehouse-log.sh [-f]                                           # the warehouse's server log (pgAudit lines among it)
scripts/partner-cert.sh issue ORG-XYZ [--csr their.csr]                 # a partner system's client certificate (mutual TLS)
scripts/partner-cert.sh revoke ORG-XYZ                                  # revoke it (offboarding does this)
scripts/ingest-scans.sh DIR                                             # scanned paper into the OCR inbox (<file>.json beside each)
scripts/review-scan.sh list | show ID | fetch ID | approve ID | correct ID FILE | reject ID   # low-confidence OCR
scripts/replica-drill.sh                                                # the standby streams and can take over (profile replica)
scripts/bao.sh init | unseal | import | rotate KEY | compose ARGS       # secrets vault (profile vault)
HDW_SECRETS=openbao scripts/realdata.sh ...                             # real-data mode with secrets from OpenBao, not .env
scripts/afya-id-check.sh                                                # Afya ID matching, end to end (synthetic records)
scripts/kafka-cluster-check.sh                                          # 3-broker Kafka survives one broker down (overlay below)
docker compose --profile core --profile pipeline --profile nifi run --rm nifi-setup   # (re)build the NiFi flow
sh deploy/kubernetes/validate.sh                                        # build and schema-check the Kubernetes manifests
docker exec hdw-archiver-1 python verify.py                             # what the raw archive holds
docker exec hdw-airflow-1 airflow dags trigger hdw_warehouse_build      # run the pipeline now (it also runs every 15 minutes)
```

Every long-running service has `restart: unless-stopped`, so the stack comes back by itself after a reboot (checked 7 Nov 2026: warehouse, connectors, backup, WAL archiving and the next pipeline run all recovered). Backups run when the `backup` service starts and every 24 hours after; WAL ships at least every 60 seconds. Run the restore drill and FHIR validation from CI or a nightly scheduler; both record their result in `audit`, and Prometheus alerts on failures or stale backups.

## Tests

```bash
opa test policy/                                           # policy tests (OPA 1.22)
docker compose run --rm -e TEST_ADMIN_DSN=postgresql://hdw_dbt:<password>@warehouse:5432/hdw api python -m pytest -q tests
docker compose --profile core --profile tools run --rm dbt build      # data tests run before every publish
```

## Status (7 Nov 2026)

Phase 1 is built and tested on a 7 GB laptop, with 16 services running together:
- Warehouse, row-level security (fails closed), pipeline with inserts, updates and deletes, write-audit-publish.
- 104 policy tests, 207 data tests, 24 API tests (now 118, 319 and 30: see below).
- Keycloak token through APISIX; Superset dashboard queries.
- **Backups:** WAL archiving and base backups to object storage. The restore drill matches the live warehouse on every key table, including a change made 17 seconds after the base backup.
- **Monitoring:** 4 scrape targets up, 13 alert rules (unit-tested), and the Grafana dashboard. The exporter login can read counts only, never audit rows.
- **Raw archive:** 58,076 change events in Iceberg, exactly matching Kafka minus 2 deletion markers.
- **FHIR validation:** 800 sampled resources across all 17 types, identified and de-identified, 0 errors. A deliberately broken Encounter is rejected.
- **Airflow:** the 15-minute build and nightly reconciliation both succeed; all 6 reconciliation checks pass.

Phase 2 (ML), built and tested 7 Nov 2026 alongside the 16 services above:
- **ML zone:** schema `ml`, de-identified (research IDs, stay keys, month-level dates, sensitive codes removed), consent-filtered and point in time. 908 discharges from 1,614 admissions; 16 data checks; rebuilt by Airflow after every publish without ever blocking one.
- **Access:** `hdw_ml` now reads only `ml` and `mart` (it could previously read every identifiable table). Notebooks run on their own network and cannot reach Kafka, the API, OPA, object storage or the sources.
- **JupyterHub and MLflow:** sign-in, notebooks, experiment tracking and the model registry, checked end to end in a real kernel.
- **Readmission model:** version 3 registered as `candidate` with a model card and accuracy by age, sex and facility. It is at chance level on the synthetic data, as expected, and not approved.

Whiteboard data, built and tested 16 Nov 2026 (four stages, one commit each):
- **Costs and insurance:** every patient invoice split into 11 cost categories (consultation, tests, procedures, theatre, stay, attendant, meals, medicines, transport, other); coverage type, limits and premiums; premium payments; pre-authorisations (amount, purpose, decision, approver); yearly benefit balances; facility ownership; referral source and destination.
- **Investigations and procedures:** a laboratory information system as a new source; new domain `diagnostics` (LOINC-coded orders, results with reference ranges, reports, copies of records kept as evidence); procedures, theatre bookings, discharge summaries, symptoms and advice.
- **Pharmacy:** new domain `pharmacy` (medicines with active ingredients and strengths, prescriptions, dispensing, stock-outs).
- **Operations:** new domain `operations` (asset register with medical devices and maintenance, ward beds, staffing, utilities).
- 52 published tables, 17 marts (dashboard views), 319 data tests, 118 policy tests, 30 API tests.
- **API:** 11 more FHIR types (ServiceRequest, Observation for lab results and vital signs, DiagnosticReport, DocumentReference, Procedure, Medication, MedicationRequest, MedicationDispense, ChargeItem, Device, Location), Claim with `use=preauthorization`, and KPI areas costs, insurance, investigations, theatre, pharmacy and operations. HIV, mental-health and substance-use labels apply to the new tests and prescriptions as to every other record.

Phase 3, built and tested 16 Nov 2026:
- **Search over clinical notes:** `GET /api/v1/notes/search?q=...` over discharge summaries, admission and visit notes and report conclusions (PostgreSQL full-text search, ranked, with highlighted snippets). Authorised as a FHIR DocumentReference search; row-level security applies underneath, and roles whose access masks free text are refused. 4 more API tests (34 in all).
- **OMOP research model:** 9 OMOP CDM 5.4 tables in schema `omop` (1,566 people, 5,214 visits, 12,267 measurements), built with the ML zone and read by data scientists. Same rules as the ML zone plus a keyed per-patient date shift; 3 privacy tests. Clinical codes are kept as source values until an OMOP vocabulary is loaded.
- **FHIR exchange:** a HAPI FHIR 8.12 server (profile `exchange`) loaded by `exchange-load`, which reads the Data API as the partner: 2,632 records for the 94 patients who consented to sharing with ORG-HIE1. Airflow refreshes it every hour (`hdw_exchange_refresh`), so records a partner may no longer see are gone within the hour. Partners read it through the gateway (Keycloak token, GET only, role `partner`).
- **Superset:** four more dashboards (Costs and Insurance, Clinical Services, Pharmacy, Operations) over the 11 newer views; every chart's query checked.

Hardening, built and tested 17 Nov 2026:
- **Keycloak kept current:** `keycloak-sync` runs after Keycloak on every start and adds whatever `hdw-realm.json` has that the realm lacks; on the existing realm it added 14 scopes, the JupyterHub client and the exchange client. JupyterHub sign-in through Keycloak tested end to end: data scientist in, data engineer in as admin, clinician refused (the test found and fixed a bug that refused everyone).
- **OMOP vocabularies:** schema `vocab` and `scripts/load-omop-vocab.sh` for the Athena download; the research model maps ICD-10, LOINC and units to standard concepts when loaded (tested with local test concepts, then removed). Not loaded yet: the download needs a free Athena account.
- **Exchange loader on real credentials:** it signs in as its own Keycloak service client, `hdw-exchange-hie1`, whose service account carries the partner role and organisation.
- **No unsigned doors:** the exchange server has no published port; MLflow has sign-in. Training signs in as `trainer` and cannot change the production model; only `approver` can copy a version into `readmission_30d_production` and make it `champion` (8 permission checks pass).
- **FHIR notes search:** `GET /fhir/DocumentReference?_content=...` and reads by id, under the same rules as `/api/v1/notes/search`; the four note kinds pass the HL7 validator with 0 errors. 37 API tests.

Pilot week 3 (Stream B), built and tested 17 Nov 2026:
- **Readmission risk:** `POST /fhir/Encounter/{id}/$readmission-risk` scores a finished stay and returns a FHIR RiskAssessment, stored in `serving.risk_assessment` and readable as `GET /fhir/RiskAssessment`. Checked like a read of that patient's record and only for care (TREAT, ETREAT). Features come from `serving.readmission_features_live`, which shares its SQL with training (macros/readmission.sql) and runs under the caller's row-level security: identical to the training features on all 908 training stays. It scores only with an approved `champion`; until one exists it answers 503, unless `HDW_PREDICTION_ALLOW_CANDIDATE=true` (dev only), which uses the newest candidate and marks every result preliminary and not for care. 39 API tests.
- **Drift report:** `docker compose --profile core --profile ml --profile ml-jobs run --rm ml-drift` compares recent discharges with the model's training stays (Evidently: drift of every feature and the score) and with its test stays (accuracy, and AUROC, sensitivity and calibration by age band, sex and facility, small groups hidden). Results, both HTML reports and an `alert` tag go to the MLflow experiment `readmission-30d-monitoring`. First run: 5 of 24 columns drifted, AUROC 0.43 against 0.42 at training (chance level, as expected on synthetic data), no alert. Its own image (`ml/monitoring`): Evidently 0.7 does not run on pandas 3.

Security checklist and drift schedule, 17 Nov 2026:
- **Security checklist:** [docs/security-checklist.md](docs/security-checklist.md), 61 controls with status, evidence and gate; 14 must be closed before real patient data (go/no-go list at its end). `scripts/security-check.sh` runs the automatable checks; add `--live` with the services up to probe every entry point.
- **Drift report weekly:** Airflow runs it every Monday at 03:00 (`hdw_ml_drift_weekly`, in the orchestration profile, needs `ml` running); a run with an alert fails.

Security build, 17 Nov 2026 (go/no-go items):
- **Real-data mode** (`compose.realdata.yml`, `scripts/realdata.sh`): one TLS proxy, one-time codes for every person, no test users or password grant, Keycloak-only tokens, no dev secrets, alerts to a real mail server. The realm hardening was tested on a copy of the realm, then deleted: after the right password Keycloak demands authenticator setup, the password grant is refused, and the exchange service client still works.
- **TLS:** proxy tested with the certificate verified against the local CA, TLS 1.1 refused, HSTS set. The warehouse accepts TLS in every mode, and the API's connections use it.
- **pgAudit** (migration 021): direct database sessions audited per login, values never logged.
- **Alert routing:** Alertmanager emails every alert; tested end to end into Mailpit, the laptop mail catcher (http://localhost:8025).
- **Image scan and upgrades:** `scripts/scan-images.sh` (Trivy), results in [docs/image-scan.md](docs/image-scan.md). Upgrades (Grafana 12.4.14, Prometheus 3.15.1, SeaweedFS 4.52, kafka-exporter 1.11.0, security updates in the images built here) cut critical findings from 87 to 25 (with the exporter move and Kafka 4.4 below); each fixable one left has a reason and a date in the checklist. Every test suite passed again afterwards, and with MLflow down the prediction endpoint now answers 503 in about 2 seconds instead of hanging.
- `scripts/security-check.sh`: 0 FAIL on the laptop.

Laptop items, 17 Nov 2026:
- **Monitoring:** the warehouse alert metrics (`hdw_*`) now come from sql_exporter 0.24.12 with the same names, so postgres-exporter is upgraded to 0.20.1 (its critical scan finding cleared). Every metric checked in Prometheus; the monitoring-gap alert now also covers a missing metric from any of the five alert queries; rule tests pass.
- **Exchange partners:** each partner has its own partition on the exchange server, named by its org_id, and the gateway sends every request to the partition of the org_id in the caller's token. `scripts/add-exchange-partner.sh` and `scripts/remove-exchange-partner.sh` onboard and offboard one (Keycloak client and secret, partition; offboarding purges the data). Tested with a temporary second partner: it saw none of the first partner's patients (404 by id, 403 on its partition), then was removed cleanly. The loader now also purges deleted records and earlier versions after every load, so a withdrawn consent leaves no copy in the server's history.

Kafka 4.4.0, 18 Nov 2026: upgraded from 4.3.2 and built with the Alpine security updates (`pipeline/kafka`), which clears its critical scan finding; the Kafka volume was copied first, to `hdw_kafka-data-backup-20261118`. Connectors, change capture (`scripts/cdc-check.sh`: insert, update and delete reached staging in about 2 seconds), the raw archive, the audit trail (API tests) and kafka-exporter all checked. Kafka still runs metadata version 4.3, so going back to 4.3.2 is possible; to make the upgrade final once you are satisfied (no way back afterwards):

```bash
docker compose exec kafka /opt/kafka/bin/kafka-features.sh --bootstrap-server localhost:9092 upgrade --release-version 4.4
```

Laptop controls, 18 Nov 2026:
- **Column encryption** (migration 022): national IDs and insurance member numbers are stored as AES-256 ciphertext (pgcrypto) in the live tables and the patient history. The key, `HDW_COLUMN_KEY` in `.env` (`scripts/init-env.sh` adds it), is never in the database: dbt, the migrations and the API get it as a connection setting, so it appears in no statement or audit log, and every other session reads NULL. Clinicians still see the national ID through the API; data scientists and dashboards never do. Publishing stays incremental (the encryption is deterministic: zero rows rewritten on a rebuild). The change-capture staging copies and the raw archive keep the values as the source sends them. Changing the key: set the new one, restart the API, run dbt.
- **Retention** (migration 023): one table, `governance.retention_policy`, sets how long each kind of record is kept (access log and publish records 7 years, pipeline and quality logs 2 years, raw archive 7 years, backups 7 days: placeholders until the data protection officer confirms them). Enforced daily by the Airflow DAG `hdw_retention_daily`, the archiver (old rows deleted, snapshots older than 7 days expired, unreferenced files removed from object storage) and the backup sidecar; every run is recorded in `audit.pipeline_run`. Tested on throwaway data: old months and rows deleted, the archive's deleted rows gone from storage.
- **One login per person on the workbench:** `scripts/add-ml-user.sh` / `remove-ml-user.sh` (see [ml/README.md](ml/README.md)); the shared `scientist` MLflow password and the shared notebook database login are gone. Checked end to end in a real kernel: the notebook ran as `ml_scientist` and MLflow user `scientist`, pgAudit recorded the reads under that login.
- **Branch protection on `main`:** a pull request with one approval, linear history, no force pushes or deletion. Administrators can still push directly until a second reviewer exists.

Production controls, 18 Nov 2026 (all tested on this laptop with synthetic data):
- **National IDs sealed from landing** (migration 024): the change-capture staging tables and the raw archive hold them sealed with a public key (RSA 3072, OpenPGP), so the Kafka Connect sink, which logs its connection settings, and the archiver hold no secret. The private half is stored encrypted with `HDW_COLUMN_KEY`; only dbt opens values, once each (cached in the deterministic form of 022). The existing archive was resealed and its old snapshots and files removed. Kafka still carries the values for its 7-day retention.
- **Bulk export** (`GET /fhir/$export`, `/fhir/Patient/$export`; FHIR Bulk Data, async): partners and data scientists only (new policy action `export`, never under break-glass), each type read under the same row-level security, consent and masks as a search, NDJSON files kept 24 hours for the requester only, every step audited. Tested: a partner's export holds exactly the patients it can search; a data scientist's is de-identified.
- **Mutual TLS for partner systems:** see real-data mode above. Tested with valid, missing, revoked and other organisations' certificates, and forged headers.
- **Standby replica** (profile `replica`): streams every change over a replication slot; the replication login can only replicate. Alerts on lag and on a disconnected slot holding WAL. `scripts/replica-drill.sh` promotes a copy of the standby in a throwaway container (no network, no archiving) and checks it is writable with the latest data. Failover itself is manual, below.
- **OCR for scanned paper:** `scripts/ingest-scans.sh` puts scans (PDF, PNG, JPEG, TIFF) with a metadata file into the inbox; the OCR worker keeps each original unchanged, reads it with Tesseract 5 and lands it in staging; dbt publishes `diagnostics.scanned_document` (migration 026) under row-level security, served as FHIR DocumentReference with the text as a second attachment unless free text is masked. Below 80 mean word confidence a person decides (`scripts/review-scan.sh`). Apache Tika was tried and left out: 4.2 moved OCR settings to an engine configuration that does not give word confidence, and it needs about 1 GB more.
- **Audit search** (profile `audit-search`): Fluent Bit ships the Data API's audit events and the pgAudit lines to OpenSearch; auditors search them with `GET /api/v1/audit/search`. The warehouse now logs to files (volume `warehouse-logs`), so use `scripts/warehouse-log.sh` instead of `docker compose logs warehouse`.
- **Secrets vault** (profile `vault`): OpenBao; see `scripts/bao.sh`. Each notebook user gets an 8-hour warehouse login named after them (`v-<person>-…`) when OpenBao is set up; the MLflow login still comes from `scripts/add-ml-user.sh`.

Failover, if the warehouse is lost (production does this with CloudNativePG): stop anything still writing to the old warehouse; promote the standby (`docker compose exec warehouse-replica psql -U postgres -c "SELECT pg_promote()"`); point the services at it by giving it the name `warehouse` on the network (`docker network disconnect hdw hdw-warehouse-1`, `docker network disconnect hdw hdw-warehouse-replica-1`, then `docker network connect --alias warehouse hdw hdw-warehouse-replica-1`) and restart the services that hold connections; check with `scripts/security-check.sh --live` and the API tests; then rebuild a new standby from it. Never start the old warehouse again alongside the promoted one.

Afya ID, 19 Nov 2026 (design: the doc "Afya ID: one patient identifier across the Data Lakehouse"):
- **One ID per person:** every patient is now keyed by a random Afya ID, `AFY-XXXX-XXXX-XXC` (10 random Crockford base-32 characters and a check character), replacing the old `patient_id` derived from the national ID, which could be reversed. Old IDs still resolve (identifier system `legacy`).
- **The register** (schema `mpi`, migration 029): every identifier a person is known by, as a keyed hash plus an encrypted value, never in plain: hospital number, national ID, SHA number (cover from the government fund), each insurer's member number, the legacy ID. `mpi.sync()` runs before each build: a known identifier links at once, then the national ID, then a score on name, birth date, sex, phone and facility (two different national IDs never link automatically); uncertain matches get a provisional Afya ID and wait in `mpi.review_item` for a person (`SELECT mpi.decide(<item>, <afya id or NULL>, '<who>')`); merges keep the retired ID pointing at the survivor. `scripts/afya-id-check.sh` tests all of it.
- **Find a person:** `POST /fhir/Patient/_search` with `identifier=<system>|<value>` (`national-id`, `ehr-mrn`, `sha`, `insurer/ORG-PAYA`, `legacy`, `afya`, or the full system URI). The value is hashed inside the warehouse and never logged (the warehouse logs no statement parameters); a GET with an identifier is refused. Someone the caller may not see looks exactly like nobody. Policy action `lookup`: clinicians by anything, claims officers by SHA or insurer numbers, data scientists and partners not at all. The gateway allows 30 lookups a minute; alerts on guessing (more than 20 misses in 15 minutes) and volume (more than 100 people an hour).
- **Pull the record:** `GET /fhir/Patient/{afya id}/$everything` (every part, each under its own decision, paged) and `GET /api/v1/afya/{afya id}/timeline` (one dated list).
- **Records viewer** (http://localhost:8000/viewer, Keycloak role `data_steward`, test user `dev.data_steward`): type any identifier and see the record identified and exactly as research sees it, side by side, records withheld from research marked. A reason is required and audited; every opening raises an alert for compliance.
- **Review queue** in the records viewer (tab "Review queue", `GET`/`POST /api/v1/afya/review`): the provisional record beside its candidates, "Same person" or "A different person", with a reason.
- **The Afya app's connection** (the app itself is separate): Keycloak client `afya-app` (public, PKCE), CORS at the gateway for its origin (`HDW_AFYA_APP_ORIGINS`), and [the integration guide](docs/afya-app-integration.md).

Also on 19 Nov: MLflow for people sits behind Keycloak (oauth2-proxy, http://localhost:5001; jobs keep basic auth inside Docker), `scripts/realdata.sh` and `scripts/bao.sh compose` read secrets from OpenBao (`HDW_SECRETS=openbao`), and `compose.kafka-cluster.yml` is the production Kafka layout (3 brokers, replication 3, 2 in sync; `scripts/kafka-cluster-check.sh`: one broker down loses and stops nothing, two down refuses writes). Switch to it before real data, as the connectors snapshot again into a new cluster.

NiFi and Kubernetes, 19 Nov 2026:
- **NiFi** (profile `nifi`, migration 031) for sources that cannot do change capture. The demo: an old bed board (`legacy.bed_status`, outside the Debezium publication). Every minute NiFi reads the rows whose `updated_at` moved past the last one it read, and every night at 02:30 the whole table (catching a change committed late with an older timestamp); it upserts them into `staging.legacy_bed_status` (as `hdw_nifi`, which may write that table only, over verified TLS) and publishes each row to `nifi.legacy.bed_status`, which the archiver keeps beside the change-capture topics (op `r`). HTTPS with a local-CA certificate; passwords stored encrypted in the flow. Alert `NiFiLandingStale` after 26 hours without a landing. Polling cannot see deletes; the source would need a deleted flag. Tested: 500 rows land and publish; three updates give exactly three messages and three archive rows; the polling position survives a restart.
- **Kubernetes manifests** (`deploy/kubernetes`): CloudNativePG warehouse (3 instances, synchronous standby, Barman Cloud plugin backups), Strimzi Kafka (3 nodes) and Connect with the three connectors, the API, archiver, OPA, Valkey and APISIX, Keycloak with a hardened realm import, secrets from OpenBao through External Secrets, default-deny network policies, restricted pods. `validate.sh` checks all 41 resources strictly against Kubernetes' and the operators' schemas. Not yet applied to a real cluster.

Not built yet: automatic failover across sites and a second site; NiFi and the other add-on services on Kubernetes.

## Before production

- Run PostgreSQL with CloudNativePG: synchronous replica, replica cluster at a second site, WAL archive to object-locked storage.
- Run 3 Kafka brokers with replication factor 3 and `min.insync.replicas=2`.
- Set `AUTH_MODE=oidc` on the API, and run OPA as a sidecar in each API pod.
- Run OpenBao with three nodes and auto-unseal (or give the three unseal shares to three people), and remove `.env` and `.bao/` from the server once `scripts/bao.sh import` has run. Turn off Keycloak direct-access grants and delete the dev users.
- Put MLflow behind Keycloak (oauth2-proxy) instead of its own passwords.
- Add off-site backups with object lock. Confirm the retention periods.
- Once a second reviewer exists, make branch protection apply to administrators too.
