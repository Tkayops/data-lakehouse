# Security checklist

For the pilot's go/no-go review. Each control has a status, the evidence for it, and a gate: what must be done
**before real patient data** reaches the test server, and what can wait until **production**. Checked against the code
on 17 November 2026; the platform holds synthetic data only.

**Status:** Done (built and tested) · Partial · Open (not built) · Process (needs people or paperwork, not code)

**Check it yourself:** `scripts/security-check.sh` runs the automated checks below (marked ⚙); add `--live` with the
services running to probe every entry point. On 17 November: 0 FAIL, 6 WARN, every WARN listed here as Open.

## Summary

| | Done | Partial | Open | Process |
|---|---|---|---|---|
| Controls | 37 | 3 | 16 | 5 |

**Before real patient data (go/no-go):** 14 items, marked **Real data** in the Gate column. Four are configuration
changes (MFA; remove the dev users and the password grant; Keycloak-only tokens; no dev-only fallback secrets), five
are build work (TLS, disk encryption, database audit, alert routing, a vulnerability scan), and five are process
(impact assessment and agreements, access review, incident response, staff training, host hardening).

## 1. Identity and access

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 1.1 | Every data request needs a valid token; missing, malformed or forged tokens are refused | Done ⚙ | API tests; gateway test; `--live` probes | |
| 1.2 | Role, purpose of use, SMART scopes and patient consent decide every request (Open Policy Agent); unknown or unreachable policy means no access | Done | 118 policy tests; API fail-closed tests | |
| 1.3 | Row-level security inside the database; a connection without session context sees no rows | Done | migration 007; `search.clinical_note` checked as `hdw_api` with no context | |
| 1.4 | No database logins for people; each service login sees only what it needs (`hdw_bi`: dashboard views; `hdw_ml`: ML zone, OMOP and vocabularies; monitoring: counts only) | Done | migrations 007, 010, 013, 018, 019; workbench test: 5 identifiable schemas refused | |
| 1.5 | Second factor (one-time code) for staff sign-in | **Open** ⚙ | Not configured in the realm | **Real data** |
| 1.6 | Password policy (14 characters, not the username or email) and brute-force lockout | Done ⚙ | `hdw-realm.json` | |
| 1.7 | Short tokens (5 minutes) and idle sign-out (30 minutes) | Done ⚙ | `hdw-realm.json` | |
| 1.8 | No test users or password grant outside the laptop | **Open** ⚙ | 10 `dev.*` users; password grant on `hdw-portal` for testing | **Real data** |
| 1.9 | The API accepts Keycloak tokens only | **Open** ⚙ | Dev mode also accepts local test tokens; `HDW_AUTH_MODE=oidc` switches it | **Real data** |
| 1.10 | Emergency access (break-glass) is allowed, recorded and alerted | Done | Audit; Prometheus alert `BreakGlassUsed` | |
| 1.11 | Partners reach only the exchange server: their own Keycloak role, read only, consented records only | Done | Gateway checks (partner 200, clinician 403, writes refused); loader signs in as `hdw-exchange-hie1` | |
| 1.12 | One login per person everywhere | Partial | Notebook users share the `hdw_ml` database login and the MLflow `scientist` login; MLflow has its own passwords | Production |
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
| 2.8 | Retention periods for audit, raw archive and backups, enforced | **Open** | Audit table is partitioned by month to make retention cheap; no periods set | Production |

## 3. Audit and monitoring

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 3.1 | Every API call audited as FHIR AuditEvent, including refusals and failed sign-ins; if the audit cannot be written, the request fails | Done | API tests; alert `AuditWriteFailures` | |
| 3.2 | Keycloak records sign-ins and admin changes | Done ⚙ | `hdw-realm.json` | |
| 3.3 | Each risk prediction stored with the model version and the exact inputs | Done | `serving.risk_assessment`; API tests | |
| 3.4 | Audit of direct database sessions (pgAudit) | **Open** | Not installed | **Real data** |
| 3.5 | 13 alerts (outages, stale pipeline or backup, audit or policy failures, break-glass, denial spikes) | Done | `monitoring/prometheus/rules`, unit-tested | |
| 3.6 | Alerts reach a person (email or pager) | **Open** | No Alertmanager routing | **Real data** |
| 3.7 | Audit search for investigations (OpenSearch) | **Open** | `GET /api/v1/audit` for auditors only | Production |

## 4. Network and transport

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 4.1 | Every service listens on this machine only (127.0.0.1) | Done ⚙ | 14 published ports, all localhost | |
| 4.2 | Services without their own sign-in publish no port (the exchange server) | Done ⚙ | `compose/exchange.yml` | |
| 4.3 | Notebooks on their own network: no route to Kafka, the API, the policy engine, object storage or the sources | Done | Workbench test: 7 services unreachable | |
| 4.4 | Rate limit at the gateway (600 requests a minute per client) | Done | `gateway/apisix/apisix.yaml` | |
| 4.5 | TLS for every connection that leaves the server (gateway, sign-in) and for database connections | **Open** ⚙ | Plain HTTP, acceptable only on localhost | **Real data** |
| 4.6 | Mutual TLS for partner systems | **Open** | | Production |
| 4.7 | Test server hardened: firewall, updates, SSH keys only | Process | Server not provisioned | **Real data** |

## 5. Encryption at rest and secrets

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 5.1 | Object storage encrypts its data (backups, raw archive, models) | Done | `weed server -filer.encryptVolumeData` | |
| 5.2 | Encrypted disks on the server | **Open** | Host setting | **Real data** |
| 5.3 | Column encryption for national IDs | **Open** | Planned with pgcrypto | Production |
| 5.4 | Random secrets per environment; `.env` readable by its owner only; never committed | Done ⚙ | `scripts/init-env.sh`; `.gitignore` | |
| 5.5 | No service starts on a built-in dev password | Partial ⚙ | 20 compose settings fall back to `-dev-only` values when `.env` lacks them; `init-env.sh` sets them all | **Real data** |
| 5.6 | Secrets in a vault, rotated, per-user database credentials (OpenBao) | **Open** | | Production |

## 6. Application and supply chain

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 6.1 | Input validation; SQL injection attempts refused | Done | API integration tests | |
| 6.2 | Every image and Python package pinned to an exact version | Done ⚙ | `security-check.sh` | |
| 6.3 | Images built here run as a non-root user | Done ⚙ | Dockerfiles | |
| 6.4 | No usage telemetry leaves the platform (MLflow, Evidently, dbt) | Done | Environment settings in the images | |
| 6.5 | Vulnerability scan of images and packages | **Open** | None yet (for example Trivy) | **Real data** (one scan), then every build |
| 6.6 | Change control: private repository, reviewed changes | Partial | Private repository; no branch protection or required review | Production |
| 6.7 | Independent penetration test | **Open** | Budgeted yearly | Production |

## 7. Availability and integrity

| # | Control | Status | Evidence | Gate |
|---|---|---|---|---|
| 7.1 | Continuous WAL archiving and daily base backups; restore drill rebuilds and matches the live warehouse | Done | Restore drill | |
| 7.2 | Bad data is never published (write-audit-publish: one failing test blocks the whole publish) | Done | Publish safety test; 372 data tests | |
| 7.3 | Every service restarts after a reboot | Done | Reboot test | |
| 7.4 | Backups off the server, with object lock | **Open** | Backups are on the same machine's object storage | Production |
| 7.5 | Replica, failover and a second site | **Open** | | Production |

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

1. Require a second factor for every staff account (1.5).
2. Remove the `dev.*` users and turn off the password grant (1.8); set `HDW_AUTH_MODE=oidc` (1.9).
3. Name a reviewer and review role assignments (1.13).
4. Complete the impact assessment and the partner data-sharing agreements (2.7).
5. Install pgAudit (3.4) and route alerts to a person (3.6).
6. Put TLS on the gateway, Keycloak and database connections (4.5); harden the server (4.7); encrypt its disks (5.2).
7. Generate every secret with `init-env.sh` and confirm none falls back to a `-dev-only` value (5.5).
8. Scan the images once and fix anything critical (6.5).
9. Write the incident response plan (9.1) and train the staff who will use the platform (9.2).
10. Run `scripts/security-check.sh --live` on the server: no FAIL, and no WARN left from this list.
