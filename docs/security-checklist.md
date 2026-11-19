# Security checklist

For the pilot's go/no-go review. Each control has a status, the evidence for it, and a gate: what must be done
**before real patient data** reaches the test server, and what can wait until **production**. Checked against the code
on 19 November 2026; the platform holds synthetic data only.

**Status:** Done (built and tested) · Partial · Open (not built) · Process (needs people or paperwork, not code)

**Check it yourself:** `scripts/security-check.sh` runs the automated checks below (marked ⚙); add `--live` with the
services running to probe every entry point. On 18 November: 0 FAIL, 4 WARN (dev fallback settings, administrators
can bypass review on `main`, this laptop's disk is not encrypted, OpenBao's unseal shares kept on this laptop), each
listed here.

## Summary

| | Done | Partial | Open | Process |
|---|---|---|---|---|
| Controls | 52 | 2 | 3 | 5 |

**Before real patient data (go/no-go):** 14 controls are marked **Real data**. Eight are built into real-data mode
(`compose.realdata.yml`, started with `scripts/realdata.sh`): one-time codes, no test users or password grant,
Keycloak-only tokens, no dev fallback secrets, TLS, database session audit, alert routing, and the image scan. What
remains needs the real server or people: encrypted disks, server hardening, and five process items (impact
assessment and agreements, access review, incident response, staff training).

## 1. Identity and access

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 1.1 | Every data request needs a valid token; missing, malformed or forged tokens are refused | Done ⚙ | API tests; gateway test; `--live` probes | |
| 1.2 | Role, purpose of use, SMART scopes and patient consent decide every request (Open Policy Agent); unknown or unreachable policy means no access | Done | 118 policy tests; API fail-closed tests | |
| 1.3 | Row-level security inside the database; a connection without session context sees no rows | Done | migration 007; `search.clinical_note` checked as `hdw_api` with no context | |
| 1.4 | No database logins for people; each service login sees only what it needs (`hdw_bi`: dashboard views; `hdw_ml`: ML zone, OMOP and vocabularies; monitoring: counts only) | Done | migrations 007, 010, 013, 018, 019; workbench test: 5 identifiable schemas refused | |
| 1.5 | Second factor (one-time code) for staff sign-in | Done (real-data mode) ⚙ | `keycloak-sync` with `REALDATA=1` requires a one-time code from every person. Tested on a copy of the realm: after the right password, Keycloak demands authenticator setup before any sign-in | **Real data** |
| 1.6 | Password policy (14 characters, not the username or email) and brute-force lockout | Done ⚙ | `hdw-realm.json` | |
| 1.7 | Short tokens (5 minutes) and idle sign-out (30 minutes) | Done ⚙ | `hdw-realm.json` | |
| 1.8 | No test users or password grant outside the laptop | Done (real-data mode) ⚙ | Real-data mode deletes the `dev.*` users and never re-creates them, and turns the password grant off on every client; tested on the realm copy (password grant refused, service client still works) | **Real data** |
| 1.9 | The API accepts Keycloak tokens only | Done (real-data mode) ⚙ | `compose.realdata.yml` sets `AUTH_MODE=oidc`; JupyterHub on Keycloak too | **Real data** |
| 1.10 | Emergency access (break-glass) is allowed, recorded and alerted | Done | Audit; Prometheus alert `BreakGlassUsed` | |
| 1.11 | Partners reach only the exchange server: their own Keycloak role, read only, consented records only, and only their own partition | Done | Gateway checks (partner 200, clinician 403, writes refused); one partition per partner, chosen from the org_id in the token: a second test partner got 404 for the first's patient and 403 for its partition; onboarding and offboarding scripts (offboarding purges the partition) | |
| 1.12 | One login per person everywhere | Done ⚙ | Each data scientist has their own warehouse login (`ml_<name>`, a member of `hdw_ml`, reads audited) and MLflow user with their own experiment: `scripts/add-ml-user.sh`, removed with `scripts/remove-ml-user.sh`, listed with `--list`. JupyterHub hands them to that person's notebook only; no shared login is left. Jobs (training, drift) keep their service logins; MLflow passwords are MLflow's own, but people never see or type them | Production |
| 1.13 | Regular access review: who holds which role | Process | No review yet | **Real data** |

## 2. Data protection and privacy

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 2.1 | Fields masked by access level (names, IDs, contact details, free text) | Done | API tests; masking unit tests | |
| 2.2 | Sensitivity labels (HIV, mental health, substance use) hide records without the matching label, in every API, search and export | Done | API tests on tests, medicines and notes; exchange counts | |
| 2.3 | Consent: research refusals honoured in the ML zone and OMOP; sharing with a partner only with consent | Done | dbt tests `ml_consent_and_labels_respected`, `omop_consent_and_labels_respected` | |
| 2.4 | De-identification for research: keyed research IDs and stay keys, per-patient date shift, ages capped at 90, no free text, sensitive codes removed | Done | dbt tests `ml_no_direct_identifiers`, `omop_no_identifiers_or_free_text`, `omop_dates_are_shifted` | |
| 2.5 | Dashboards show aggregates only, counts under 5 hidden | Done | `mart` views; Superset reads `mart` only | |
| 2.6 | Free-text search refused where text would be masked | Done | API tests | |
| 2.7 | Impact assessment (DPIA), lawful basis, data-sharing agreement with each partner | Process | Not started | **Real data** |
| 2.8 | Retention periods for audit, raw archive and backups, enforced | Done ⚙ (periods to confirm) | `governance.retention_policy` (migration 023): access log and publish records 7 years, pipeline and quality logs 2 years, raw archive 7 years, backups 7 days. Enforced daily by the DAG `hdw_retention_daily` (whole months dropped), the archiver (rows deleted, snapshots older than 7 days expired, unreferenced files removed) and the backup sidecar; each run in `audit.pipeline_run`. The periods are placeholders until the data protection officer confirms them (2.7); the pgAudit log is kept 7 days on the server and 7 years in OpenSearch (3.7) | Production |
| 2.9 | One patient identifier that reveals nothing; lookups by identifier limited and watched | Done ⚙ | Afya ID (migration 029): random, with a check character, replacing an ID that could be reversed to the national ID. Identifiers held only as keyed hashes and encrypted values; lookups by POST only, never logged, unknown and hidden answered alike, policy action `lookup` per role and identifier type, 30 a minute at the gateway, alerts on guessing and volume; data stewards' side-by-side view needs a reason and raises an alert | Production |

## 3. Audit and monitoring

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 3.1 | Every API call audited as FHIR AuditEvent, including refusals and failed sign-ins; if the audit cannot be written, the request fails | Done | API tests; alert `AuditWriteFailures` | |
| 3.2 | Keycloak records sign-ins and admin changes | Done ⚙ | `hdw-realm.json` | |
| 3.3 | Each risk prediction stored with the model version and the exact inputs | Done | `serving.risk_assessment`; API tests | |
| 3.4 | Audit of direct database sessions (pgAudit) | Done ⚙ | pgAudit 18 (migration 021): administrators everything, notebooks, dashboards and auditors every read, dbt schema changes; values never logged. Tested: a notebook-login read appears with login, application and table | **Real data** |
| 3.5 | 13 alerts (outages, stale pipeline or backup, audit or policy failures, break-glass, denial spikes) | Done | `monitoring/prometheus/rules`, unit-tested | |
| 3.6 | Alerts reach a person (email or pager) | Done ⚙ | Alertmanager emails every alert and its resolution (`HDW_ALERT_*`); tested end to end into the laptop mail catcher. Real-data mode requires a real mail server and recipient | **Real data** |
| 3.7 | Audit search for investigations (OpenSearch) | Done | Profile `audit-search`: Fluent Bit ships the Data API's audit events (from Kafka) and the pgAudit lines (from the warehouse's log files) to OpenSearch 3.8 (TLS, security plugin, no demo users); auditors search both with `GET /api/v1/audit/search` (free text, login, patient, outcome, dates), which is itself audited, as is every OpenSearch query. Indices deleted after 7 years (ISM) | Production |

## 4. Network and transport

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 4.1 | Every service listens on this machine only (127.0.0.1) | Done ⚙ | 14 published ports, all localhost | |
| 4.2 | Services without their own sign-in publish no port (the exchange server) | Done ⚙ | `compose/exchange.yml` | |
| 4.3 | Notebooks on their own network: no route to Kafka, the API, the policy engine, object storage or the sources | Done | Workbench test: 7 services unreachable | |
| 4.4 | Rate limit at the gateway (600 requests a minute per client) | Done | `gateway/apisix/apisix.yaml` | |
| 4.5 | TLS for every connection that leaves the server (gateway, sign-in) and for database connections | Done ⚙ | Real-data mode: one TLS proxy (TLS 1.2+, HSTS) in front of the gateway, Keycloak, Superset, JupyterHub, Grafana, MLflow and Airflow, every other port closed. Warehouse TLS in every mode; the API's connections use it. Tested: certificate verified against the CA, TLS 1.1 refused. Calls between containers on the one host stay plain | **Real data** |
| 4.6 | Mutual TLS for partner systems | Done ⚙ | Real-data mode: partners connect on the TLS proxy's port 9445 with a client certificate from the partner CA (`scripts/partner-cert.sh`: issue, sign a partner's request, revoke; revocation list checked), and the gateway refuses a partner token on any other port or with another organisation's certificate. Tested: own certificate 200; none, revoked, other organisation's, or forged headers refused. Offboarding revokes; the pre-flight requires a valid certificate per partner | Production |
| 4.7 | Test server hardened: firewall, updates, SSH keys only | Process | Server not provisioned | **Real data** |

## 5. Encryption at rest and secrets

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 5.1 | Object storage encrypts its data (backups, raw archive, models) | Done | `weed server -filer.encryptVolumeData` | |
| 5.2 | Encrypted disks on the server | **Open** ⚙ | A host setting (LUKS on the data volume), made when the server is set up; `security-check.sh` reports it. This laptop's Docker data is not encrypted | **Real data** |
| 5.3 | Column encryption for national IDs | Done ⚙ | pgcrypto, migration 022: national IDs and insurance member numbers, in the live tables and the patient history, are AES-256 ciphertext. The key (`HDW_COLUMN_KEY` in `.env`) is never in the database: dbt, the migrations and the API receive it as a connection setting, so it is in no statement or log; any other session reads NULL. Staging and the raw archive hold them sealed from the moment they land (migration 024: a public key seals them, so the change-capture sink and the archiver hold no secret; its private half is encrypted with `HDW_COLUMN_KEY`, so only dbt opens them). Kafka carries them for its 7-day retention (5.2) | Production |
| 5.4 | Random secrets per environment; `.env` readable by its owner only; never committed | Done ⚙ | `scripts/init-env.sh`; `.gitignore` | |
| 5.5 | No service starts on a built-in dev password | Done ⚙ | `scripts/realdata.sh` refuses to start while any secret would fall back to a `-dev-only` value | **Real data** |
| 5.6 | Secrets in a vault, rotated, per-user database credentials (OpenBao) | Done ⚙ | Profile `vault`: OpenBao 2.7 (TLS, integrated storage, 3 unseal shares, 2 needed). `scripts/bao.sh` imports the secrets, runs docker compose from them (rendered in memory, then deleted), rotates one (`rotate KEY`), and issues each notebook user an 8-hour warehouse login of their own (`v-<person>-…`, dropped when it expires) through JupyterHub's AppRole; OpenBao's own warehouse login is known only to it. On a server: give the shares to their holders, delete `.bao/init.json` and `.env` | Production |

## 6. Application and supply chain

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 6.1 | Input validation; SQL injection attempts refused | Done | API integration tests | |
| 6.2 | Every image and Python package pinned to an exact version | Done ⚙ | `security-check.sh` | |
| 6.3 | Images built here run as a non-root user | Done ⚙ | Dockerfiles | |
| 6.4 | No usage telemetry leaves the platform (MLflow, Evidently, dbt) | Done | Environment settings in the images | |
| 6.5 | Vulnerability scan of images and packages | Done ⚙ (findings open) | `scripts/scan-images.sh` (Trivy 0.76.1). After the upgrades on 17 and 18 Nov: 25 critical (from 87), each fixable one with a reason and a date below; [image-scan.md](image-scan.md) | **Real data** (fix or accept the criticals), then every build |
| 6.6 | Change control: private repository, reviewed changes | Partial ⚙ | Private repository; since 18 Nov `main` needs a pull request with one approval, keeps a linear history and refuses force pushes and deletion. Administrators can still push directly: turn on "include administrators" once a second reviewer exists | Production |
| 6.7 | Independent penetration test | **Open** | Budgeted yearly | Production |

### Scan findings (17 November 2026)

**Done:** critical findings down from 87 to 25, and high from 2,400 to 1,419 (rescan in [image-scan.md](image-scan.md)).
Grafana 12.1.0 → 12.4.14, Prometheus 3.5.0 → 3.15.1, SeaweedFS 3.97 → 4.52 (data kept: the archive and the restore
drill verified), kafka-exporter 1.9.0 → 1.11.0, postgres-exporter 0.17.1 → 0.20.1 (the warehouse alert metrics moved to
sql_exporter 0.24.12 with the same names), Kafka 4.3.2 → 4.4.0 with the Alpine updates applied (18 Nov); Debian or Alpine security updates built into the warehouse, APISIX,
TLS proxy, Superset and Airflow images; fixed Authlib, PyJWT, certifi, Brotli and uv in Superset and Airflow; newest
builds of the other images. Every suite passed again on the new images (policy, data, API, FHIR validation, restore
drill, gateway, exchange, Superset charts, alert rules, Grafana, Airflow).

**What remains: 14 fixable critical findings, each with a reason**

| Image | Critical | Why it stays | When it can go |
|---|---|---|---|
| `hdw/superset` | 5 | Pillow: its only fixed release needs Python 3.11; Superset 6.1 runs 3.10 | A Superset release on Python 3.11 |
| `hapiproject/hapi` | 4 | Spring, OpenTelemetry agent, Brotli: no newer HAPI build | The next HAPI release |
| `quay.io/debezium/connect` | 2 | Netty: fixed in 3.7.1, released 17 Nov | 1 December (two weeks old) |
| `postgres:18.6`, `hdw/postgres` | 1 + 1 | Go runtime in the helper `gosu`: fixed in the 18.7 image, released 15 Nov | 29 November |
| `hdw/airflow` | 1 | certifi bundled inside pip, used only when installing packages | The next pip release |

The other 11 have no fix released (libxml2, zlib, SQLite and OpenSSH in Debian 12): accepted, rescanned with every
build. Scan again after each image change: `scripts/scan-images.sh`.

## 7. Availability and integrity

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 7.1 | Continuous WAL archiving and daily base backups; restore drill rebuilds and matches the live warehouse | Done | Restore drill | |
| 7.2 | Bad data is never published (write-audit-publish: one failing test blocks the whole publish) | Done | Publish safety test; 372 data tests | |
| 7.3 | Every service restarts after a reboot | Done | Reboot test | |
| 7.4 | Backups off the server, with object lock | **Open** | Backups are on the same machine's object storage | Production |
| 7.5 | Replica, failover and a second site | Partial ⚙ | Profile `replica`: a hot standby streams every change (lag and disconnected-slot alerts); `scripts/replica-drill.sh` promotes a copy of it and checks it holds the latest data (drill: change on the standby in 0.9 s, promoted in 0.4 s). Failover is a manual step (README); automatic failover and a second site come with CloudNativePG in production | Production |

## 8. Machine learning

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 8.1 | Training data de-identified and consent-filtered; notebooks isolated | Done | Section 2; workbench test | |
| 8.2 | Model approval enforced: the training job cannot approve; only `approver` can change the production model | Done | 8 MLflow permission checks. The approver's own path still needs one run by a person | |
| 8.3 | Care predictions only from an approved model; anything else refused or marked "not for care" | Done ⚙ | API tests; 503 without an approved model | |
| 8.4 | Drift and accuracy by age, sex and facility checked every week, with an alert | Done | Evidently job, Airflow `hdw_ml_drift_weekly` | |
| 8.5 | Model card with subgroup accuracy for every version | Done | MLflow run artifacts | |

## 9. People and process

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 9.1 | Incident response and breach notification plan with named contacts | Process | Not written | **Real data** |
| 9.2 | Staff trained on handling patient data and on break-glass | Process | Not done | **Real data** |
| 9.3 | Runbooks for operating the platform | Done | README troubleshooting and operations; the full documentation | |

## Before real patient data: the go/no-go list

On the server:
1. Encrypt the data volume (5.2) and harden the host: firewall, updates, SSH keys only (4.7).
2. Put the server's certificate in `certs/server/` (or run `HDW_PUBLIC_HOST=<host> scripts/make-certs.sh` and
   distribute the local CA), and set in `.env`: `HDW_PUBLIC_HOST`, `HDW_KEYCLOAK_PUBLIC_URL=https://<host>:8443`,
   `HDW_BIND_ADDR` (the address users reach), and the alert mail settings `HDW_ALERT_SMTP`, `HDW_ALERT_EMAIL_FROM`,
   `HDW_ALERT_EMAIL_TO` (and `HDW_ALERT_SMTP_USER` and `HDW_ALERT_SMTP_PASSWORD` if the mail server needs them).
3. Start only through `scripts/realdata.sh` (its pre-flight refuses dev secrets, plain addresses or missing settings).
   That brings in 1.5, 1.8, 1.9, 3.4, 3.6, 4.5 and 5.5.
4. Take the image updates as they come due (table under 6.5: Debezium 1 Dec, PostgreSQL 18.7 29 Nov), and scan
   again after each build (6.5).
5. Run `scripts/security-check.sh --realdata --live`: no FAIL.

With people:
6. Complete the impact assessment and the partner data-sharing agreements (2.7).
7. Name a reviewer and review role assignments (1.13).
8. Write the incident response plan with named contacts (9.1), and train the staff who will use the platform (9.2).
