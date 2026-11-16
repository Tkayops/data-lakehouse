# Integration contract

Every component in this repo builds against the names and shapes below. Change them here first.

## Services (Docker Compose, network `hdw`)

| Service      | Image / build                     | Internal address      | Host port | Profile        |
|--------------|-----------------------------------|-----------------------|-----------|----------------|
| warehouse    | postgres:17                       | warehouse:5432        | 5433      | core           |
| valkey       | valkey/valkey:8                   | valkey:6379           | —         | core           |
| opa          | openpolicyagent/opa               | opa:8181              | 8181      | core           |
| api          | ./api                             | api:8000              | 8000      | core           |
| kafka        | apache/kafka:4.0.0                | kafka:9092            | —         | core           |
| source-ehr   | postgres:17 (wal_level=logical)   | source-ehr:5432       | 5434      | pipeline       |
| connect      | quay.io/debezium/connect          | connect:8083          | 8083      | pipeline       |
| dbt          | ./pipeline/dbt (one-shot)         | —                     | —         | pipeline       |
| keycloak     | quay.io/keycloak/keycloak         | keycloak:8080         | 8080      | identity       |
| apisix       | apache/apisix (standalone mode)   | apisix:9080           | 9080      | identity       |
| airflow      | apache/airflow                    | airflow:8080          | 8082      | orchestration  |
| superset     | apache/superset                   | superset:8088         | 8088      | bi             |
| meta-db      | postgres:17 (Keycloak/Airflow/Superset metadata) | meta-db:5432 | — | identity, orchestration, bi |

Production runs the same images on Kubernetes; in production OPA is a sidecar in each API pod.

## Warehouse database `hdw` (PostgreSQL)

One database. The five business domains plus supporting areas are **schemas**, linked by real foreign keys:

| Schema               | Purpose                                                        |
|----------------------|----------------------------------------------------------------|
| staging              | Mirror of source tables written by the Debezium JDBC sink       |
| core                 | Conformed dimensions: patient index, facility, provider, payer, vendor, product, date, code sets |
| clinical_inpatient   | Admissions, diagnoses, procedures, medication administration    |
| clinical_outpatient  | Visits, appointments, diagnoses, prescriptions                 |
| finance              | Patient accounts, invoices, payments, GL, budgets              |
| sales                | Customers, products/packages, orders                            |
| claims               | Coverage, claims, claim lines, adjudication, remittance        |
| procurement          | Suppliers, purchase orders, receipts, stock                     |
| mart                 | De-identified aggregate views for dashboards                    |
| governance           | Dataset catalogue, column PII tags, consent, consent restrictions, security labels |
| audit                | AuditEvent, Provenance, pipeline run log, data-quality results  |

Database roles: `hdw_owner` (migrations), `hdw_loader` (Debezium sink + dbt), `hdw_api` (Data API, subject to RLS), `hdw_bi` (Superset, `mart` only), `hdw_ml` (notebooks and training jobs: schemas `ml` and `mart` only, read-only by default; see ml/README.md), `hdw_auditor`.

### Session context set by the API (read by row-level security)

The API runs every query in a transaction and first calls `SET LOCAL` for:

| Setting                   | Example            | Meaning                                                    |
|---------------------------|--------------------|------------------------------------------------------------|
| `app.purpose`             | `TREAT`            | Declared purpose of use                                     |
| `app.actor_ids`           | `u-123,ORG-HIE1`   | Caller's user id and organisation, matched against consent actors |
| `app.facility_ids`        | `F001,F002`        | `*` = no facility restriction                               |
| `app.payer_org`           | `ORG-PAYA`         | `*` = no payer restriction                                  |
| `app.max_confidentiality` | `R`                | Highest confidentiality code the caller may see (N < R < V) |
| `app.sensitivity`         | `HIV,PSY`          | Sensitivity tags the caller may see                          |
| `app.consent_permit_org`  | `ORG-HIE1`         | `*` = not required; otherwise only patients with an active permit consent for this org |
| `app.break_glass`         | `true`/`false`     | Clinician emergency override of consent restrictions        |

Row-level security fails closed: if any setting is missing (for example the API forgot to set it), no rows are returned. "No restriction" must be stated explicitly with `*`.

## Identity (Keycloak realm `hdw`)

Realm roles: `clinician`, `claims_officer`, `finance_analyst`, `sales_analyst`, `procurement_officer`, `executive`, `data_scientist`, `partner`, `auditor`, `data_engineer`.

Clients: `hdw-api` (resource server / audience), `hdw-portal` (public, PKCE; direct-access grants enabled **in dev only**), `superset` (confidential).

Access-token claims used by the API:

| Claim                 | Type            | Example                          |
|-----------------------|-----------------|----------------------------------|
| `sub`                 | string          | user id                          |
| `preferred_username`  | string          | `dr.achieng`                     |
| `realm_access.roles`  | string[]        | `["clinician"]`                  |
| `scope`               | space-separated | `openid user/*.rs hdw/clinical_inpatient.read` |
| `facility_ids`        | string[]        | `["F001"]`                       |
| `clearance`           | string          | `N`, `R` or `V`                  |
| `sensitivity`         | string[]        | `["PSY"]`                        |
| `org_id`              | string          | `ORG-PAYA` (partners only)       |

Scopes: SMART v2 FHIR scopes (`user/Encounter.rs`, `user/*.rs`) for `/fhir`; `hdw/<domain>.read` (or `hdw/*.read`) for `/api/v1` datasets; `hdw/audit.read` for the audit endpoint.

In development the API also accepts HS256 tokens signed with `DEV_JWT_SECRET` (`scripts/dev_token.py`), so it can be tested without Keycloak. Production accepts only RS256 tokens from the Keycloak JWKS.

## Policy decision (OPA)

Package `hdw.authz`. The API calls `POST http://opa:8181/v1/data/hdw/authz/decision` with `{"input": ...}`.

### Input

```json
{
  "subject": {
    "id": "u-123",
    "roles": ["clinician"],
    "scopes": ["user/*.rs"],
    "facility_ids": ["F001"],
    "clearance": "R",
    "sensitivity": [],
    "org_id": null
  },
  "action": "read",
  "purpose": "TREAT",
  "resource": {
    "kind": "fhir",
    "type": "Encounter",
    "domains": ["clinical_inpatient"],
    "patient": "P000001",
    "labels": {"confidentiality": "N", "sensitivity": []}
  },
  "consents": [
    {"status": "active", "provision": {"type": "deny", "purpose": ["HRESCH"], "actor": []},
     "period": {"start": "2025-01-01", "end": null}}
  ]
}
```

- `action`: `read` (one record) or `search` (many).
- `resource.kind`: `fhir` (type = FHIR resource type), `dataset` (type = `schema.table`), `aggregate` (mart views and KPIs; `domains` lists the source domains), `audit`.
- `resource.patient` and `consents` are present only for single-patient requests. Multi-patient consent filtering happens in SQL.
- `resource.labels` is present only when a single record's labels are known.

### Output (`decision`)

```json
{
  "allow": true,
  "level": "care_team",
  "reasons": ["role clinician has care_team access to clinical_inpatient"],
  "mask_tags": [],
  "row_filter": {
    "purpose": "TREAT",
    "facility_ids": ["F001"],
    "payer_org": null,
    "max_confidentiality": "R",
    "sensitivity": [],
    "consent_permit_org": null,
    "break_glass": false
  },
  "alerts": []
}
```

Access levels, most to least: `full`, `care_team`, `own`, `consent`, `coded`, `masked`, `deidentified`, `aggregate`, `none`.

`mask_tags` are column tags the API must remove or generalise. Columns carry these tags in `governance.dataset_column.pii_tag`:
`name`, `national_id`, `phone`, `email`, `address`, `birth_date` (generalise to year), `free_text`, `patient_id` (replace with research ID).

| Level         | mask_tags                                                                 |
|---------------|---------------------------------------------------------------------------|
| full, care_team, own, consent | none                                                      |
| coded         | free_text, phone, email, address                                          |
| masked        | name, national_id, phone, email, address, birth_date, free_text           |
| deidentified  | masked tags + patient_id                                                  |
| aggregate     | only `resource.kind = aggregate` is allowed                               |

Alerts: `break_glass` when a clinician's `ETREAT` request overrides a consent denial.
