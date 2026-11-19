-- 033 SIMBIS slice 2 (encounters) + the sensitivity crosswalk.
--
-- SIMBIS clinical data carries no sensitivity labels, but the platform masks sensitive records by label
-- (governance.label_ok: a row is shown only if its labels are a subset of the viewer's cleared labels, e.g. HIV, PSY).
-- So nothing clinical can be published until its labels are derived from the codes it carries. This migration adds
-- that crosswalk, and the first clinical slice — outpatient visits (master_visitentry) as encounters — uses it to
-- label a visit from its clinic/department. Later slices (diagnoses, labs, drugs) use the same crosswalk.
--
-- Additive: a governance reference table + function, a staging table and view, and UNION branches in dbt. Nothing
-- existing changes. DRAFT: the rule set below is a starting point for clinical/governance sign-off, not a final list.

SET ROLE hdw_owner;

-- ---------------------------------------------------------------------------------------------------------------
-- Sensitivity crosswalk: code/text -> sensitivity label. Rules match a value for a given system by exact code,
-- code prefix (ICD ranges), or a case-insensitive text pattern (clinic names, test/drug names). Labels are the
-- upper-case codes the access policy uses (HIV, PSY, …). Governance owns this table; everyone may read it.
CREATE TABLE IF NOT EXISTS governance.sensitivity_rule (
  id           bigserial PRIMARY KEY,
  match_system text NOT NULL,          -- 'icd10' | 'department' | 'lab-name' | 'drug-name' | 'loinc' | …
  match_type   text NOT NULL CHECK (match_type IN ('exact', 'prefix', 'ilike')),
  pattern      text NOT NULL,
  label        text NOT NULL CHECK (label ~ '^[A-Z]{2,12}$'),
  note         text,
  active       boolean NOT NULL DEFAULT true,
  UNIQUE (match_system, match_type, pattern, label)
);
GRANT SELECT ON governance.sensitivity_rule TO PUBLIC;

-- The labels for one value under one system (empty array when nothing matches).
CREATE OR REPLACE FUNCTION governance.sensitivity_labels(match_system text, value text) RETURNS text[]
  LANGUAGE sql STABLE PARALLEL SAFE
  AS $$
    SELECT coalesce(array_agg(DISTINCT r.label), '{}'::text[])
      FROM governance.sensitivity_rule r
     WHERE r.active AND r.match_system = $1 AND nullif(trim(value), '') IS NOT NULL
       AND ((r.match_type = 'exact'  AND upper(trim(value)) = upper(r.pattern))
         OR (r.match_type = 'prefix' AND upper(trim(value)) LIKE upper(r.pattern) || '%')
         OR (r.match_type = 'ilike'  AND value ILIKE r.pattern))
  $$;

-- Starting rule set (review before real use). HIV: ICD-10 B20–B24, Z21, R75; CCC/HIV clinics; HIV/CD4 tests; ARVs.
-- PSY (mental health): ICD-10 chapter F; psychiatry/mental-health clinics.
INSERT INTO governance.sensitivity_rule (match_system, match_type, pattern, label, note) VALUES
  ('icd10', 'prefix', 'B20', 'HIV', 'HIV disease'),
  ('icd10', 'prefix', 'B21', 'HIV', 'HIV malignant neoplasms'),
  ('icd10', 'prefix', 'B22', 'HIV', 'HIV other named diseases'),
  ('icd10', 'prefix', 'B23', 'HIV', 'HIV other conditions'),
  ('icd10', 'prefix', 'B24', 'HIV', 'HIV unspecified'),
  ('icd10', 'prefix', 'Z21', 'HIV', 'asymptomatic HIV status'),
  ('icd10', 'prefix', 'R75', 'HIV', 'laboratory evidence of HIV'),
  ('icd10', 'prefix', 'F',   'PSY', 'mental and behavioural disorders (chapter F)'),
  ('department', 'ilike', '%HIV%', 'HIV', NULL),
  ('department', 'ilike', '%CCC%', 'HIV', 'comprehensive care clinic'),
  ('department', 'ilike', '%comprehensive care%', 'HIV', NULL),
  ('department', 'ilike', '%mental%', 'PSY', NULL),
  ('department', 'ilike', '%psychiat%', 'PSY', NULL),
  ('lab-name', 'ilike', '%HIV%', 'HIV', NULL),
  ('lab-name', 'ilike', '%CD4%', 'HIV', NULL),
  ('lab-name', 'ilike', '%viral load%', 'HIV', 'refine if HBV/HCV viral loads share the term'),
  ('drug-name', 'ilike', '%dolutegravir%', 'HIV', NULL),
  ('drug-name', 'ilike', '%tenofovir%', 'HIV', NULL),
  ('drug-name', 'ilike', '%efavirenz%', 'HIV', NULL),
  ('drug-name', 'ilike', '%antiretroviral%', 'HIV', NULL)
ON CONFLICT DO NOTHING;

-- ---------------------------------------------------------------------------------------------------------------
-- Slice 2: outpatient visits. Landing table (the subset of master_visitentry this slice uses). No sealed columns.
CREATE TABLE IF NOT EXISTS staging.simbis_master_visitentry (
  visitcode       text PRIMARY KEY,
  patientcode     text NOT NULL,
  department      text,
  provider_code   text,
  started_at      timestamptz,          -- consultation date+time, else registration date
  registration_date date,
  status          text,
  note            text,
  referral_source text,
  age             text,
  gender          text,
  location_code   text,
  updated_at      timestamptz NOT NULL DEFAULT now(),
  landed_at       timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT, UPDATE ON staging.simbis_master_visitentry TO hdw_loader;

-- Normalised visit/encounter view. Sensitivity is derived from the clinic/department via the crosswalk (a visit to
-- an HIV or mental-health clinic is labelled even before its diagnoses and labs arrive).
CREATE OR REPLACE VIEW staging.simbis_visits AS
SELECT visitcode,
       patientcode,
       nullif(trim(department), '')      AS department,
       nullif(trim(provider_code), '')   AS provider_code,
       started_at,
       registration_date,
       nullif(trim(status), '')          AS status,
       nullif(trim(note), '')            AS note,
       nullif(trim(referral_source), '') AS referral_source,
       nullif(trim(location_code), '')   AS facility_id,
       'N'::char(1)                       AS confidentiality,
       array_to_string(governance.sensitivity_labels('department', department), ',') AS sensitivity,
       coalesce(started_at, registration_date::timestamptz, updated_at) AS source_recorded_at,
       updated_at
FROM staging.simbis_master_visitentry;
GRANT SELECT ON staging.simbis_visits TO hdw_loader, hdw_owner;

GRANT EXECUTE ON FUNCTION governance.sensitivity_labels(text, text) TO PUBLIC;
RESET ROLE;
