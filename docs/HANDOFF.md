# Health Data Lakehouse — full handoff

This document explains **everything built, how, and why**, so a fresh assistant (or person) can continue the work.
It covers the platform, the SIMBIS hospital-system integration, the server deployment, the current paused state, and
exactly how to resume. Written 20 Nov 2026. No secrets are in this file.

---

## 1. What the system is

A **governed health "data lakehouse"** at `/home/mzeekobe/health-dw` (git: `Jiva-Technologies/data-lakehouse`,
private). It ingests data from hospital source systems, cleans and links it, and serves it as **FHIR R4**, governed
datasets, KPIs, de-identified research data (OMOP) and ML features — with access control, consent, audit, encryption
and masking enforced throughout. It runs as a set of Docker Compose services (profiles), and has Kubernetes manifests
for a cluster.

**Core stack:** PostgreSQL 18 warehouse (the one database), Kafka + Debezium (change capture), Apache NiFi (polled
sources), dbt (build + 400+ data tests), FastAPI Data API, APISIX gateway, Keycloak (OIDC/SMART-on-FHIR),
Open Policy Agent (OPA), OpenBao (secrets vault), OpenSearch (audit search), Airflow (orchestration), Superset (BI),
MLflow + JupyterHub (ML), HAPI FHIR (partner exchange), SeaweedFS (S3 object storage) + Apache Iceberg (raw archive).

**Governance model (why it matters for every mapping):**
- **Afya ID** — one random patient identifier (`AFY-XXXX-XXXX-XXC`) that unifies a person across all source systems
  and all their numbers (national ID, hospital number, SHA/NHIF number, insurer member numbers). The register is the
  `mpi` schema (migration 029). `patient_id` in the warehouse = the Afya ID; `research_id` = a keyed hash of it.
- **Sensitivity labels** — short codes (`HIV`, `PSY`, …). A row is visible only if its labels are a subset of the
  viewer's cleared labels (`governance.label_ok`). Enforced by row-level security.
- **Confidentiality clearance** (N/R/V), **consent** (FHIR Consent), **facility** scoping, **column masking**,
  **national IDs sealed at landing** (public-key seal) and **stored encrypted** (deterministic AES), **audit** of
  every access. The API asks OPA for every request; nothing is served unchecked.

---

## 2. The SIMBIS integration — the main work

**SIMBIS** is the real hospital information system: a **MariaDB 10.1 database `bliss_simbis`, 587 tables, ~14 GB**,
dumped to SQL (downloaded from SharePoint). It is a full HIS **and** ERP (clinical, billing, insurance, HR, assets).
The goal: load it into the lakehouse under the Afya ID and the governance model.

**The design (why it's shaped this way):**
- SIMBIS is a **source**, like any other. Each table lands in `staging.simbis_*`, the Afya ID register links every
  patient, and dbt publishes to the existing `core` / `clinical` / `diagnostics` / `pharmacy` / `finance` / `claims`
  / `operations` schemas. **Everything is additive** — new staging views + `UNION` branches in the published dbt
  models; nothing existing was dropped.
- **Everything keys on `patientcode`** (= `customercode`, the SIMBIS MRN → resolved to an Afya ID) and **`visitcode`**
  (the encounter). So once patients and encounters exist, every clinical/financial row attaches automatically.
- **SIMBIS is denormalised and messy** (latin1, almost all `varchar(255)`, no foreign keys, patient names copied into
  every table, `0000-00-00` dates, free-text numeric results). So each staging **view casts, trims and types**; dbt
  never sees the raw mess.
- **SIMBIS dimension keys are namespaced `SMB-<code>`** so they never collide with the demo's (`F001`, `ORG-GOV`, …).
- **Biometrics (`patient_fingerprint_info`) are never loaded** — nothing needs them and they are high-risk.

**The full plan is in [`docs/simbis-mapping.md`](simbis-mapping.md)** — read it; it has the domain-by-domain table
(every published target ← which SIMBIS tables ← what transforms/crosswalk), the gaps, and the slice order.

### What was built (migrations 032–040, the loader, the dbt unions)

| Migration | Slice | SIMBIS → warehouse |
|---|---|---|
| **032** | 1 — patients + Afya ID | `master_customer` → `core.patient` + identifiers. Adds the `simbis-mrn` system; national ID + member no. **sealed at landing**; `mpi.patient_feed`/`cover_feed` views + a **generalised `mpi.sync()`** so adding a source is a UNION branch. A SIMBIS patient sharing a national ID **merges to one Afya ID** across sources. |
| **033** | 2 — encounters + **sensitivity crosswalk** | `governance.sensitivity_rule` + `sensitivity_labels()` derive `HIV`/`PSY`/… from ICD ranges and clinic/test/drug name patterns (SIMBIS has no labels). `master_visitentry` → `core.encounter` (AMB) + `clinical_outpatient.visit`, sensitivity from the clinic. |
| **034** | foundations | `master_location`→`core.facility`, `master_doctor`→`core.provider`, insurers/TPAs→`core.organization` (via a **payer crosswalk** `governance.simbis_payer_map` + `simbis_payer()`), items/services/drugs→`core.product`. Plus **LOINC** (`lab_loinc_map`) and **drug** (`drug_rxnorm_map`) crosswalk skeletons. Aligned slices 1–2 to `SMB-` keys + the payer crosswalk. |
| **035** | 3/4/6 — inpatient, diagnoses, vitals | `master_ipvisitentry` → IMP encounters + `clinical_inpatient.admission`; `dischargesummary`; `consultation_icd`/`discharge_icd` → diagnosis (ICD-10, primary+secondary); `ip_vitalio` → one LOINC-coded `observation` per vital (unpivot). |
| **036** | 5 — labs + radiology | `resultentry_lab` → lab_result (value + reference range **parsed**) + service_request; `lab_tests` → test_definition; `resultentry_radiology` → diagnostic_report. Sensitivity from test name. |
| **037** | 7 — pharmacy | drug products → `pharmacy.medication`; `ipmedicine_prescription` → `medication_request`. (Dispense deferred.) |
| **038** | 8/9 — finance + claims | billing headers → `finance.invoice`; patient master → `claims.coverage` (payer crosswalk, member no. sealed); `ip_nhifprocessing` → `claims.claim`. (Charge-line detail deferred.) |
| **039** | 10 — operations | `assets_register` → `operations.asset`. |
| **040** | crosswalk content (PR #2, NOT yet on the deploy branch) | 33 real Kenyan payers → canonical `ORG-*`; 60 common lab tests → LOINC + `governance.loinc_for()`; `scripts/simbis-crosswalk-gaps.sh` to find unmapped names after a real load. |

**The loader** ([`pipeline/simbis/loader.py`](../pipeline/simbis/loader.py), `compose/simbis.yml` profile `simbis`,
`scripts/simbis-load.sh`): a MariaDB to restore the dump into, and a **table-registry loader** (23 table jobs) that
streams each SIMBIS table (server-side cursor, so a 14 GB table won't fill memory), cleans each row, and upserts into
`staging.simbis_*`. The warehouse's sealing trigger encrypts sensitive columns on write, so the loader holds no key.
Add a table = add a `JOBS` entry. `--table X` / `--since DATE` supported.

**Everything above was verified with synthetic data** (on the laptop and again on the server): patients → Afya IDs,
cross-source merge by national ID, encounters/labs with sensitivity derived (e.g. an HIV-clinic visit is hidden from a
clinician without the HIV clearance and shown to one with it), invoices, claims, assets — all published and
Afya-ID-keyed. The real 14 GB load is in progress on the server (section 5).

### Deferred / open in the mapping
Charge-item lines, medication dispense, procedures, depreciation, preauth/remittance; filling the LOINC/drug/payer
crosswalk **contents** for the hospital's real catalogue (the dump's reference catalogs are empty — `simbis-crosswalk-gaps.sh`
lists the real names after a load); and the **consent decision** — SIMBIS has no data-sharing/research consent, so
`governance.consent` needs a default policy before any partner/research sharing.

---

## 3. Repos, branches, PRs

- **Canonical:** `Jiva-Technologies/data-lakehouse` (origin). `main` has slices 1–10 (merged via PR #1).
- **Personal / deploy source:** `Tkayops/data-lakehouse` — a private mirror the user pushed all branches to; the
  **server deploys from this** (via a read-only deploy key). The laptop's `gh` is logged in as **Tkayops**.
- **Open PRs to the canonical repo:**
  - **PR #2 `simbis-crosswalks`** — migration 040 (payer/LOINC crosswalk content) + the gaps script. **Not merged.**
  - **PR #3 `deploy-fixes`** — the fresh-deploy fixes found while deploying (see section 4). **Not merged.**
- The **server is on branch `deploy-fixes`**, which is `main` + the deploy fixes but **without migration 040**
  (so on the server the payer/LOINC crosswalks fall back to slugs/none until #2 is merged in).

---

## 4. The server deployment

**Server:** `ssh bruce@20.164.100.72` (Azure, host `ABCDOne`, Ubuntu 24.04, 8 vCPU, 31 GB RAM, 495 GB disk).
Password login (the password was expired on first use and the user reset it). Repo at `~/health-dw`.

**Deployed as Docker Compose, then switched to real-data mode.** Key gotchas and fixes (all real, all because this
was the **first truly-fresh deploy** — the laptop had masked them through incremental history):

1. **`bruce` is uid 1002, not 1000.** The login shell isn't in the `docker` group, so **run docker as
   `sg docker -c "..."`**. And containers that read mounted TLS certs directly (NiFi uid 1000, OpenSearch uid 1000)
   couldn't read cert dirs that were `0700` owned by 1002 — fixed with `chmod` (keys became group/other-readable; a
   cleaner fix is ACLs or running those containers as the host uid).
2. **`hdw_dbt` role ordering** (committed fix): migration 021 configures `hdw_dbt`, but `migrate.sh` created it only
   *after* the migration loop → 021 fails on an empty DB. Now created in migration **001**.
3. **Demo-EHR staging stubs** (committed fix): migration 032's feed views union `staging.ehr_patients` /
   `billing_coverages`, which change-capture creates at runtime → the views can't compile on a fresh/SIMBIS-only DB.
   032 now creates empty stubs.
4. **MariaDB row format** (committed fix): SIMBIS has 130+ column tables; restoring the 10.1 dump into 11.4 fails with
   *"Row size too large (> 8126)"* unless InnoDB uses `--innodb-default-row-format=dynamic --innodb-strict-mode=0`
   (added to `compose/simbis.yml`).

Fixes 2–4 are **PR #3** (`deploy-fixes`).

**Real-data mode** (`scripts/realdata.sh`): hardened posture — TLS proxy as the single entry (`https://20.164.100.72:9443`,
partner mTLS `:9445`), Keycloak hardened (**dev users deleted, one-time codes required, password grant off**), all
other ports closed, TLS enforced, secrets checked for dev fallbacks. Pre-flight requires a Keycloak public URL
(set to `https://20.164.100.72:8443`), a server cert (local CA, regenerated to cover **IP 20.164.100.72**), a partner
CA (created with `ORG-HIE1`), and alert email. **Alert email is a PLACEHOLDER** (`smtp.placeholder.invalid`) because
the user deferred it — **alerting does nothing until a real `HDW_ALERT_SMTP`/from/to is set and monitoring reloaded.**

**OpenBao** is initialized and unsealed; `.env`/partners/dev-users imported. Unseal shares + root token are in
`.bao/init.json` **on the server** — these should be split among people and the file removed.

The stack ran **30+ services healthy** in real-data mode. (The on-demand `exchange-load` exited once — not in the
SIMBIS path, revisit later.)

---

## 5. Current state — PAUSED mid real-data load

The user paused to shut the laptop; **the server keeps running independently.**

- **Real-data mode is UP** on the server.
- **Warehouse reset clean**: demo CDC connectors (`source-ehr`, `sink-staging`) deleted, demo source stopped,
  `staging.*` + the `mpi` register truncated (0 rows, 0 persons). `sink-audit` kept.
- The **14 GB SIMBIS dump is at `~/bliss_simbis.sql`** on the server (verified byte-for-byte against the laptop copy).
- It is **restoring, detached** (via `setsid`, survives SSH/laptop shutdown), into MariaDB container
  `hdw-simbis-source-1`, database `bliss_simbis`, by `~/simbis_restore.sh` → log `~/simbis_restore.log`. It was at
  **~77 / 587 tables (~2.3 GB)** when paused, accelerating after `innodb_flush_log_at_trx_commit=2` was set. **It is
  done when `~/simbis_restore.log` contains `RESTORE_EXIT=0`.**

The real PHI dump **also sits on the laptop** at `~/sharepoint-load/bliss_simbis_2026-09-10_15-30-01.sql` (unencrypted
disk — the user's to manage).

---

## 6. How to resume (the exact next steps)

All server commands run docker via `sg docker -c "..."`. Reconnect first (clear any stale control socket on the
laptop: `rm -f ~/.ssh/cm-hdw-*`, then `ssh bruce@20.164.100.72`, re-enter the password).

1. **Confirm the restore finished:** `grep RESTORE_EXIT ~/simbis_restore.log` → want `RESTORE_EXIT=0`. If it failed
   partway, check the last error, fix, drop/recreate `bliss_simbis` (keeping `innodb_default_row_format=dynamic`,
   `innodb_strict_mode=0`), and re-run `~/simbis_restore.sh`.
2. **Load SIMBIS into staging:** `cd ~/health-dw && sg docker -c "docker compose --profile core --profile simbis run --rm simbis-load"`
   (loads all 23 table jobs → `staging.simbis_*`). Watch the per-table counts; it logs counts only, no PHI.
3. **Build the warehouse:** run dbt — `mpi.sync()` runs first (assigns Afya IDs), then it publishes `core.patient`,
   encounters, diagnostics, pharmacy, finance, claims, assets. Either trigger the Airflow DAG `hdw_warehouse_build`,
   or `sg docker -c "docker compose --profile core --profile tools run --rm dbt build"`.
4. **Verify:** real counts in `core.patient` / `core.encounter` / `diagnostics.lab_result` etc.; check the review
   queue (`mpi.review_item`) for unsure Afya-ID matches (resolve in the records viewer or `mpi.decide(...)`).
5. **Then, operationally:** wire a real `HDW_ALERT_SMTP` + reload monitoring; merge PR #2 (crosswalk content) and
   PR #3 (deploy fixes); run `scripts/simbis-crosswalk-gaps.sh` to list real payer/lab names still unmapped; make the
   **consent-policy decision** before any partner/research sharing; distribute the OpenBao unseal shares and remove
   `.bao/init.json`; confirm Azure disk encryption (checklist 5.2).

---

## 7. Operational reference

- **Docker on the server:** always `sg docker -c "docker compose ... "` (uid 1002 isn't in the docker group session).
- **Secrets:** generated by `scripts/init-env.sh` into `.env` (gitignored); never printed. Column key in `PGOPTIONS`.
- **Warehouse psql:** `sg docker -c "docker exec -i hdw-warehouse-1 psql -U postgres -d hdw"`. Functions that reveal
  sealed/encrypted columns need `-e PGOPTIONS="-c hdw.column_key=<from .env>"`.
- **Access:** `https://20.164.100.72:9443` (local-CA cert; import `certs/ca/ca.crt` to avoid browser warnings).
- **Memory note:** the project memory `simbis-server-deploy.md` has a short version of the resume state.

---

## 8. One-line summary for the next assistant

> A governed health lakehouse is deployed in real-data (hardened) mode on `20.164.100.72`; the real 14 GB SIMBIS
> hospital database is restoring into MariaDB there (detached); when `~/simbis_restore.log` shows `RESTORE_EXIT=0`,
> run the SIMBIS loader then dbt build to publish everything under the Afya ID, and verify counts. All mappings are
> built and synthetic-validated; run docker as `sg docker -c`, and alerting is on a placeholder SMTP until a real one
> is set.
