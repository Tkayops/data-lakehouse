-- 035 SIMBIS slice 3–4–6: inpatient encounters, discharge summaries, diagnoses, and vitals.
-- Everything keys on patientcode (Afya ID) and visitcode (encounter), joins the SMB- dimensions (034), and derives
-- sensitivity from codes/clinic via the crosswalk (033). Additive. DRAFT; primary mappings, see deferred notes.

SET ROLE hdw_owner;

-- Landing tables -------------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS staging.simbis_master_ipvisitentry (
  visitcode text PRIMARY KEY, patientcode text NOT NULL, department text, provider_code text,
  admitted_at timestamptz, registration_date date, admission_type text, status text, note text, location_code text,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE IF NOT EXISTS staging.simbis_dischargesummary (
  patientvisitcode text PRIMARY KEY, ward text, bed text, admission_date date, discharge_date date,
  summary text, advice text, author_code text, follow_up_date date, disposition text,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE IF NOT EXISTS staging.simbis_consultation_icd (
  dx_key text PRIMARY KEY, patientvisitcode text NOT NULL, primary_icd text, secondary_icd text, recorded_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE IF NOT EXISTS staging.simbis_discharge_icd (
  dx_key text PRIMARY KEY, patientvisitcode text NOT NULL, primary_icd text, secondary_icd text, recorded_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE IF NOT EXISTS staging.simbis_ip_vitalio (
  vital_key text PRIMARY KEY, visitcode text NOT NULL, observed_at timestamptz,
  systolic numeric, diastolic numeric, pulse numeric, resp numeric, tempc numeric, spo2 numeric,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

GRANT SELECT, INSERT, UPDATE ON staging.simbis_master_ipvisitentry, staging.simbis_dischargesummary,
  staging.simbis_consultation_icd, staging.simbis_discharge_icd, staging.simbis_ip_vitalio TO hdw_loader;

-- Inpatient encounters (admission + discharge detail joined by visit) -------------------------------------------
CREATE OR REPLACE VIEW staging.simbis_admissions AS
SELECT 'simbis:ip:' || a.visitcode AS encounter_id, a.patientcode,
       case when nullif(trim(a.location_code),'') is not null then 'SMB-'||a.location_code end AS facility_id,
       case when nullif(trim(a.provider_code),'') is not null then 'SMB-'||a.provider_code end AS attending_provider_id,
       nullif(trim(ds.ward),'') AS ward, nullif(trim(a.admission_type),'') AS admission_type,
       a.admitted_at, ds.discharge_date::timestamptz AS discharged_at, nullif(trim(ds.disposition),'') AS discharge_disposition,
       nullif(trim(a.status),'') AS status, 'N'::char(1) AS confidentiality,
       array_to_string(governance.sensitivity_labels('department', a.department), ',') AS sensitivity,
       nullif(trim(a.note),'') AS note, a.updated_at AS source_recorded_at
FROM staging.simbis_master_ipvisitentry a
LEFT JOIN staging.simbis_dischargesummary ds ON ds.patientvisitcode = a.visitcode;

CREATE OR REPLACE VIEW staging.simbis_discharge_summaries AS
SELECT 'simbis:ip:' || ds.patientvisitcode AS encounter_id, ds.discharge_date::timestamptz AS written_at,
       case when nullif(trim(ds.author_code),'') is not null then 'SMB-'||ds.author_code end AS author_provider_id,
       nullif(trim(ds.summary),'') AS summary, nullif(trim(ds.advice),'') AS advice, ds.follow_up_date,
       ds.updated_at AS source_recorded_at
FROM staging.simbis_dischargesummary ds;

-- Diagnoses: primary (rank 1) and secondary (rank 2) ICD-10, OP and IP ------------------------------------------
CREATE OR REPLACE VIEW staging.simbis_visit_diagnoses AS
SELECT 'simbis:vdx:' || d.dx_key || ':' || r.rank AS diagnosis_id, 'simbis:' || d.patientvisitcode AS encounter_id,
       upper(r.icd) AS icd10_code, r.rank, d.recorded_at
FROM staging.simbis_consultation_icd d
CROSS JOIN LATERAL (VALUES (1, d.primary_icd), (2, d.secondary_icd)) AS r(rank, icd)
WHERE nullif(trim(r.icd),'') IS NOT NULL;

CREATE OR REPLACE VIEW staging.simbis_admission_diagnoses AS
SELECT 'simbis:dx:' || d.dx_key || ':' || r.rank AS diagnosis_id, 'simbis:ip:' || d.patientvisitcode AS encounter_id,
       upper(r.icd) AS icd10_code, r.rank, d.recorded_at
FROM staging.simbis_discharge_icd d
CROSS JOIN LATERAL (VALUES (1, d.primary_icd), (2, d.secondary_icd)) AS r(rank, icd)
WHERE nullif(trim(r.icd),'') IS NOT NULL;

-- Vitals: one Observation per measured vital, fixed LOINC ------------------------------------------------------
CREATE OR REPLACE VIEW staging.simbis_observations AS
SELECT 'simbis:obs:' || v.vital_key || ':' || m.loinc AS observation_id, 'simbis:ip:' || v.visitcode AS encounter_id,
       m.loinc AS loinc_code, m.val AS value_num, m.unit, v.observed_at
FROM staging.simbis_ip_vitalio v
CROSS JOIN LATERAL (VALUES
    ('8480-6', v.systolic, 'mm[Hg]'), ('8462-4', v.diastolic, 'mm[Hg]'), ('8867-4', v.pulse, '/min'),
    ('9279-1', v.resp, '/min'), ('8310-5', v.tempc, 'Cel'), ('2708-6', v.spo2, '%')
  ) AS m(loinc, val, unit)
WHERE m.val IS NOT NULL;

GRANT SELECT ON staging.simbis_admissions, staging.simbis_discharge_summaries, staging.simbis_visit_diagnoses,
  staging.simbis_admission_diagnoses, staging.simbis_observations TO hdw_loader, hdw_owner;
RESET ROLE;

-- Deferred: ward/bed from ip_bedallocation; discharge disposition detail; diagnosis sensitivity reinforcing the
-- encounter label; procedures (iptest_procedures, theatre) as a later slice.
