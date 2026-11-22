# SIMBIS → Data Lakehouse: full mapping plan

How the hospital information system **SIMBIS** (MariaDB, database `bliss_simbis`, 587 tables, a full HIS **and** ERP)
is mapped into the lakehouse. The dump is a production database, so the real load runs **on the governed server**,
not a laptop, and `patient_fingerprint_info` (biometrics) is never loaded.

This plan is the map for the whole migration. Slices 1–2 are built (see the end); the rest are specified here.

## Principles

- **SIMBIS is a source, like the demo EHR.** Each table lands in `staging.simbis_*`, the Afya ID register (`mpi`)
  gives every patient one ID across sources, and dbt publishes to the existing `core` / `clinical` / `diagnostics` /
  `pharmacy` / `finance` / `claims` / `operations` schemas. Nothing existing is dropped — each slice **adds** a
  staging view, dbt models, and a UNION branch.
- **Everything keys on `patientcode`** (= `customercode`, the SIMBIS MRN, resolved to an Afya ID in slice 1) and
  **`visitcode`** (the encounter). So once patients and encounters exist, every clinical and financial row attaches
  automatically.
- **Clean on the way in.** SIMBIS is denormalised, `latin1`, almost all `varchar(255)`, no foreign keys, with names
  copied into every table. Each staging view casts, trims, and types; dbt never sees the raw mess.
- **Governed from the first row.** Sensitivity labels are derived (they don't exist in SIMBIS), national IDs and
  member numbers are sealed at landing, and access rules apply to SIMBIS data exactly as to the demo.

## Cross-cutting foundations

These unlock multiple domains; build them before (or with) the domains that need them.

| Foundation | Why | Status |
|---|---|---|
| **Afya ID identifiers** (`mpi`, `simbis-mrn`) | one patient across all sources | ✅ built (slice 1) |
| **Sensitivity crosswalk** (`governance.sensitivity_rule`) | SIMBIS has no labels; derive HIV/PSY/… from codes & clinics | ✅ built (slice 2) — rule set needs clinical sign-off |
| **Facility/location map** | SIMBIS `locationcode` / `master_location` → warehouse facility codes (`Fxxx`) | ⬜ needed by every clinical/financial slice |
| **Provider map** | `master_doctor` / `doctor_mapping` → `core.provider` | ⬜ needed by encounters, orders, results |
| **Payer crosswalk** | `master_insurancecompany` / `tpacompany` → stable org codes + SHA detection | ⬜ refines slice-1 cover identifiers; needed by claims |
| **LOINC crosswalk** | local lab `itemcode` / `master_categorylab` → LOINC | ⬜ needed by labs + OMOP measurement |
| **Drug crosswalk** | `master_medicine` → RxNorm/ATC | ⬜ needed by pharmacy + OMOP drug_exposure |
| **Consent decision** | `governance.consent` has no SIMBIS source (see gaps) | ⬜ policy decision, not code |

## Domain-by-domain mapping

| Warehouse target | SIMBIS source table(s) | Key transforms / crosswalk | Slice |
|---|---|---|---|
| `core.patient`, patient identifiers | `master_customer` | gender/date normalise; seal national ID & member no.; identifiers → Afya ID | **1 ✅** |
| `core.encounter`, `clinical_outpatient.visit` | `master_visitentry` | consult date+time; sensitivity from clinic (crosswalk) | **2 ✅** |
| `core.facility` | `master_location`, `master_ward` | location map (foundation) | F |
| `core.provider` | `master_doctor`, `doctor_mapping`, `details_employeepayroll` | provider map; drop payroll/PII not needed | F |
| `core.organization` | `master_insurancecompany`, `master_tpacompany`, `master_company` | payer crosswalk → `ORG-*` | F |
| `core.product` | `master_item`, `master_itempharmacy`, `master_services`, `master_medicine` | type split (drug/lab/service); link to crosswalks | F |
| `clinical_inpatient.admission`, `.discharge_summary` | `master_ipvisitentry`, `master_patientadmission`, `consultation_ipadmission`, `ip_bedallocation`, `ip_bedtransfer`, `dischargesummary` | bed/ward map; admit/discharge times; `IMP` encounters | 3 ✅ |
| `clinical_*.diagnosis` | `consultation_icd`, `discharge_icd`, `master_icd` | ICD-10 already coded; sensitivity from ICD (crosswalk) | 4 ✅ |
| `diagnostics.lab_result`, `.service_request`, `.test_definition` | `resultentry_lab`, `ipresultentry_lab`, `lab_tests`, `master_categorylab` | **LOINC crosswalk**; parse `resultvalue` (value/unit/interpretation); sensitivity from test name | 5 ✅ |
| `diagnostics.diagnostic_report` (imaging) | `resultentry_radiology`, `ipresultentry_radiology` | report text/template; local → LOINC/RadLex | 5 ✅ |
| `clinical_*.observation` (vitals) | `ip_vitalio`, `dc_vitalio`, `master_iptriage` | one Observation per vital; fixed LOINC per vital | 6 ✅ |
| `pharmacy.medication`, `.medication_ingredient` | `master_medicine`, `master_medicinetype`, `master_manufacturerpharmacy`, `master_itempharmacy` | **drug crosswalk**; ingredients | 7 ✅ |
| `pharmacy.medication_request`, `.medication_dispense` | `ipmedicine_prescription`, dispenses, `billing_pharmacy` | link to medication + encounter; dose/frequency parse | 7 ✅ |
| `finance.charge_item`, `.invoice`, `.payment` | `billing_paynow`, `billing_paylater` (headers; `billing_*` line tables deferred), `adhoc_creditnote` | one charge model across services; credit notes as negatives | 8 ✅ |
| `finance.gl_entry`, `.budget` | `finance_ledger_mapping`, `budgetentry`, `budget_data`, `accumulateddepreciation` | account map; period normalise | 8 ✅ |
| `claims.coverage`, `.claim`, `.claim_line`, `.preauthorization` | `member_insurance`, `ip_nhifprocessing`, `lab_sha_ffs`, `master_insurancecompany`, visit-level `savannah_authid`/`eclaim_id` | **payer crosswalk**; SHA vs private; preauth from auth fields | 9 ✅ |
| `operations.asset` | `assets_register`, `asset_information`, `assets_depreciation`, `master_assetcategory` | asset register; depreciation | 10 ✅ |
| `procurement.*` | `master_itemtosupplier`, `master_itemmapsupplier`, PO/supplier tables | supplier map | 10 ✅ |

## What the dump can't fill

1. **`governance.consent`** — SIMBIS has a clinical consent-to-treatment form (`ipconsentform`), **not** the structured
   data-sharing/research consent the access engine checks. **Decision needed:** a default consent policy (e.g. care =
   allowed, research/partner-sharing = denied until captured), or capture consent in a new workflow. Until then,
   set a conservative default so partner/research reads don't over-share. **Highest-priority governance gap.**
2. **`diagnostics.scanned_document`** — needs the physical files via the OCR pipeline; the dump has file *references*
   (`fileurl`) only. Handle as a separate file-migration, not part of the SQL load.
3. **`operations.utility_reading`, `maintenance_work_order`** — meter readings and biomedical maintenance aren't in
   SIMBIS. Leave empty, or source elsewhere.
4. **`sales.*`** — the demo's sales domain has no hospital equivalent beyond footfall/revenue summaries; likely N/A.

## Fills itself (derived zones — not loaded from the dump)

dbt **builds** these from the published clinical/financial data, so they populate once the slices above land:
- **`mart.*`** — the five Superset dashboards (cost, clinical, pharmacy, operations, overview).
- **`ml` zone + `serving.readmission_features`** — the readmission model's features.
- **`omop.*`** — the OMOP CDM research model (conditions, drugs, measurements) — needs the LOINC/RxNorm/ICD maps in
  `omop_concept_map` wired to the SIMBIS crosswalks.

## Build sequence

1. **Slice 1 — patients + Afya ID** ✅
2. **Slice 2 — outpatient encounters + sensitivity crosswalk** ✅
3. **Foundations (F): facility, provider, organization, product masters.** Low volume, high leverage — every later
   slice joins them. Plus the **payer, LOINC and drug crosswalks** as skeletons to fill in.
4. **Slice 3 — inpatient encounters** (admissions, beds, discharge).
5. **Slice 4 — diagnoses** (ICD, quick; reinforces sensitivity labelling).
6. **Slice 5 — labs + radiology** (LOINC crosswalk; biggest clinical payload; result-value parsing).
7. **Slice 6 — vitals + clinical notes.**
8. **Slice 7 — pharmacy** (drug crosswalk).
9. **Slice 8 — billing / finance.**
10. **Slice 9 — claims / insurance** (payer crosswalk).
11. **Slice 10 — assets / procurement.**
12. **Consent decision**, then validate the derived zones (OMOP/ML/mart) build end to end.

## Data quality & operations

- **Keys & dedup:** trust `patientcode`/`visitcode`, ignore the copied `patientname`/`patientfirstname` columns.
  Orphan clinical rows (unknown visit/patient) go to a quarantine, not silently dropped.
- **Types:** money is `decimal(13,2)`; dates include `0000-00-00` (→ NULL); `age` and limits are text — parse.
- **Charset:** the dump is `latin1`; the loader reads it as such and the warehouse stores UTF-8.
- **Incremental:** most tables carry `recorddate`/`dateposted`; the loader's `--since` follows them. A full reload is
  always safe (idempotent upserts).
- **Volume:** ~14 GB. The loader streams (server-side cursor) and batches; the real load runs on the server against a
  restored MariaDB (or CDC from the live system later), never the laptop.
- **One loader, many tables:** add a table by adding an entry to `JOBS` in `pipeline/simbis/loader.py` and a staging
  view + dbt union — the pattern slices 1–2 established.

## Built so far

**Slice 1 — patients + Afya ID identifiers** ([032_simbis_patient.sql](../db/migrations/032_simbis_patient.sql)):
`simbis-mrn` system, `staging.simbis_master_customer` (national ID & member no. sealed at landing),
`staging.simbis_patients`/`simbis_cover` views, the `mpi.patient_feed`/`cover_feed` views and a generalised
`mpi.sync()` (adding a source is now a UNION branch). dbt: `core__patient`/`core__patient_identifier` union SIMBIS.
Verified (synthetic, rolled back): a SIMBIS patient sharing a national ID merged to one Afya ID; SHA cover linked.

**Slice 2 — outpatient encounters + sensitivity crosswalk**
([033_simbis_encounter.sql](../db/migrations/033_simbis_encounter.sql)): `governance.sensitivity_rule` +
`sensitivity_labels()` (ICD ranges, clinic/test/drug patterns → HIV/PSY/…), `staging.simbis_master_visitentry` +
`staging.simbis_visits` (sensitivity derived from the clinic), dbt union into `core__encounter` and
`clinical_outpatient__visit`. Verified: HIV-clinic visit labelled `HIV` and hidden from a clinician without the
clearance, shown to one with it.

**Loader** ([pipeline/simbis/loader.py](../pipeline/simbis/loader.py), [compose/simbis.yml](../compose/simbis.yml),
[scripts/simbis-load.sh](../scripts/simbis-load.sh)): a MariaDB to restore the dump into, and a table-registry loader
(`patients`, `visits`) that streams, cleans and upserts; the sealing trigger encrypts sensitive columns on write.

**Foundations** (034): facility, provider, organization (payer crosswalk) and product masters, keyed SMB-; LOINC and
drug crosswalk skeletons. **Slices 3–10** (035–039): inpatient encounters, discharge summaries, OP/IP diagnoses,
vitals (one LOINC Observation per reading), lab tests/results (value + range parsed, LOINC left-join) and radiology,
medications and prescriptions, invoices, coverage and NHIF/SHA claims, and the fixed-asset register. The loader now
has 23 table jobs. All verified with synthetic data (staging layer; cleaned up).

**Still open:** populating the LOINC/drug/payer crosswalk contents; the consent decision; the deferred detail noted in
each migration (charge-item lines, dispense, procedures, depreciation, preauth/remittance); a full `dbt build` on the
server with real sample data; and running the loader against the restored MariaDB on the server.
