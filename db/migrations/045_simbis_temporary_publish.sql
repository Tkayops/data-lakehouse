-- 045 TEMPORARY: let the SIMBIS dump publish into live/mart, behind one switch, without loosening any table rule.
--
-- SIMBIS is an HMIS used by a chain of ~64 locations (LTC-1..LTC-64). A publish dry run on the server (5 Dec 2026)
-- showed 10 of 53 tables rejected by the live tables' own rules, all because of SIMBIS mapping gaps:
--   * ~109 visits have a blank location_code (their department still names the branch, e.g. 'GENERAL OPD - Kitui');
--   * every SIMBIS patient had home facility 'SIMBIS-MAIN' (032 assumed one hospital), which is not a facility;
--   * visit status is 'completed' / 'Completed' / empty, outside planned|arrived|finished|cancelled|no-show;
--   * SIMBIS lab/radiology orders and reports carried no facility;
--   * lab results carried no interpretation (SIMBIS has no H/L/N flag);
--   * medications carried no route;
--   * bills whose patient code is not in the identity register had neither a patient nor a customer.
-- This migration fixes the staging side; the dbt side is in the build models (see docs/simbis-temporary.md).
--
-- THE SWITCH: governance.simbis_switch (one row). While it is on, the build reads SIMBIS (macro source() in dbt);
-- off, every SIMBIS source reads as empty and the next build publishes live/mart without SIMBIS rows.
-- REVERT: scripts/simbis-temp.sh revert  (switch off, restore the view definitions saved below, rebuild).
-- Rows that still cannot meet a rule are held back, not changed: see build.simbis__held_back after a build.
--
-- No existing table changes. Adds: governance.simbis_switch, governance.simbis_enabled(),
-- governance.simbis_original_views, governance.simbis_temp_views, staging.simbis_branch_location. Replaces: staging.simbis_visits,
-- staging.simbis_lab_results, staging.simbis_medications (same columns; originals saved first).

-- ---------------------------------------------------------------------------------------------------------------
-- 1. The switch. Starts ON (this migration exists to publish SIMBIS); scripts/simbis-temp.sh flips it.
CREATE TABLE IF NOT EXISTS governance.simbis_switch (
  id         int PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  enabled    boolean NOT NULL,
  changed_at timestamptz NOT NULL DEFAULT now(),
  changed_by text NOT NULL DEFAULT current_user
);
INSERT INTO governance.simbis_switch (id, enabled) VALUES (1, true) ON CONFLICT (id) DO NOTHING;

CREATE OR REPLACE FUNCTION governance.simbis_enabled() RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
  AS $$ SELECT coalesce((SELECT enabled FROM governance.simbis_switch WHERE id = 1), false) $$;
REVOKE ALL ON FUNCTION governance.simbis_enabled() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION governance.simbis_enabled() TO hdw_owner, hdw_loader;
GRANT SELECT ON governance.simbis_switch TO hdw_owner;

-- ---------------------------------------------------------------------------------------------------------------
-- 2. Keep the original definitions of the views replaced below, so `revert` can put them back exactly.
--    ON CONFLICT DO NOTHING: re-running never overwrites the first saved (original) definition.
CREATE TABLE IF NOT EXISTS governance.simbis_original_views (
  view_name  text PRIMARY KEY,
  definition text NOT NULL,
  saved_at   timestamptz NOT NULL DEFAULT now()
);
INSERT INTO governance.simbis_original_views (view_name, definition)
SELECT v, pg_get_viewdef(v::regclass, true)
FROM unnest(array['staging.simbis_visits', 'staging.simbis_lab_results', 'staging.simbis_medications']) AS v
ON CONFLICT (view_name) DO NOTHING;

SET ROLE hdw_owner;

-- ---------------------------------------------------------------------------------------------------------------
-- 3. Branch -> location code, for visits whose location_code is blank. The department ends with the branch name
--    ('GENERAL OPD -  Thika Ananas Mall'). First choice: the code most visits of that branch carry (Eldoret Zion Mall:
--    LTC-33 38,867 vs LTC-52 1). Fallback: the location whose name, without the Bliss/Medicross/Clinix prefix, is the
--    branch name. Lowest code wins a tie, so the answer is stable.
CREATE OR REPLACE VIEW staging.simbis_branch_location AS
WITH visit_branch AS (
  SELECT lower(nullif(trim(split_part(department, ' - ', 2)), '')) AS branch, nullif(trim(location_code), '') AS code
  FROM staging.simbis_master_visitentry
), by_use AS (
  SELECT DISTINCT ON (branch) branch, code
  FROM (SELECT branch, code, count(*) AS n FROM visit_branch
        WHERE branch IS NOT NULL AND code IS NOT NULL GROUP BY 1, 2) c
  ORDER BY branch, n DESC, code
), by_name AS (
  SELECT DISTINCT ON (branch) branch, code
  FROM (SELECT lower(trim(regexp_replace(locationname, '^\s*(bliss|medicross|clinix)(\s+healthcare)?\s+', '', 'i')))
               AS branch, locationcode AS code
        FROM staging.simbis_master_location) n
  ORDER BY branch, code
)
SELECT coalesce(u.branch, n.branch) AS branch, coalesce(u.code, n.code) AS location_code,
       CASE WHEN u.code IS NOT NULL THEN 'most-used code' ELSE 'location name' END AS matched_by
FROM by_use u FULL JOIN by_name n ON n.branch = u.branch;

-- ---------------------------------------------------------------------------------------------------------------
-- 4. Visits: same columns as 034. Facility: the visit's own code, else its branch's code, else SMB-UNKNOWN (a
--    placeholder location the build adds while the switch is on). Status mapped onto the warehouse vocabulary:
--    completed -> finished; empty -> arrived (the visit was registered, its outcome not recorded); anything else
--    lower-cased and left for the table rule to judge.
CREATE OR REPLACE VIEW staging.simbis_visits AS
SELECT v.visitcode,
       v.patientcode,
       nullif(trim(v.department), '')      AS department,
       case when nullif(trim(v.provider_code), '') is not null then 'SMB-' || v.provider_code end AS provider_code,
       v.started_at,
       v.registration_date,
       CASE WHEN nullif(trim(v.status), '') IS NULL THEN 'arrived'
            WHEN lower(trim(v.status)) = 'completed' THEN 'finished'
            ELSE lower(trim(v.status)) END AS status,
       nullif(trim(v.note), '')            AS note,
       nullif(trim(v.referral_source), '') AS referral_source,
       'SMB-' || coalesce(nullif(trim(v.location_code), ''), b.location_code, 'UNKNOWN') AS facility_id,
       'N'::char(1)                         AS confidentiality,
       array_to_string(governance.sensitivity_labels('department', v.department), ',') AS sensitivity,
       coalesce(v.started_at, v.registration_date::timestamptz, v.updated_at) AS source_recorded_at,
       v.updated_at
FROM staging.simbis_master_visitentry v
LEFT JOIN staging.simbis_branch_location b
       ON nullif(trim(v.location_code), '') IS NULL
      AND b.branch = lower(nullif(trim(split_part(v.department, ' - ', 2)), ''));

-- ---------------------------------------------------------------------------------------------------------------
-- 5. Lab results: same columns as 036, with an interpretation worked out from the result itself.
--    H / L: a number outside its reference range; N: inside it; POS / NEG: a recognised text result.
--    Anything else stays NULL and the build holds that result back (it is not guessed as normal).
CREATE OR REPLACE VIEW staging.simbis_lab_results AS
SELECT result_id, order_id, test_code, value_num, value_text, unit, ref_low, ref_high,
       CASE
         WHEN value_num IS NOT NULL AND ref_low  IS NOT NULL AND value_num < ref_low  THEN 'L'
         WHEN value_num IS NOT NULL AND ref_high IS NOT NULL AND value_num > ref_high THEN 'H'
         WHEN value_num IS NOT NULL AND ref_low IS NOT NULL AND ref_high IS NOT NULL   THEN 'N'
         WHEN lower(trim(value_text)) IN ('positive', 'pos', '+ve', 'reactive', 'detected', 'present', 'seen')
           THEN 'POS'
         WHEN lower(trim(value_text)) IN ('negative', 'neg', '-ve', 'non-reactive', 'non reactive', 'nonreactive',
                                          'not detected', 'absent', 'not seen', 'nil', 'none seen')
           THEN 'NEG'
       END AS interpretation,
       resulted_at
FROM (
  SELECT 'simbis:labr:' || row_key AS result_id, 'simbis:lab:' || row_key AS order_id, 'SMB-' || itemcode AS test_code,
         staging.simbis_num(resultvalue) AS value_num, nullif(trim(resultvalue), '') AS value_text,
         nullif(trim(unit), '') AS unit,
         staging.simbis_num(split_part(referencerange, '-', 1)) AS ref_low,
         staging.simbis_num(split_part(referencerange, '-', 2)) AS ref_high,
         resulted_at
  FROM staging.simbis_resultentry_lab
) r;

-- ---------------------------------------------------------------------------------------------------------------
-- 6. Medications: same columns as 037. SIMBIS records no route; say so rather than invent one.
CREATE OR REPLACE VIEW staging.simbis_medications AS
SELECT 'SMB-' || itemcode AS product_id, nullif(trim(unit), '') AS dose_form, 'unspecified'::text AS route
FROM staging.simbis_product WHERE product_type = 'drug';

GRANT SELECT ON staging.simbis_branch_location TO hdw_loader, hdw_owner;
RESET ROLE;

-- 7. Keep this migration's definitions too, so `scripts/simbis-temp.sh on` can put them back after a revert.
CREATE TABLE IF NOT EXISTS governance.simbis_temp_views (
  view_name  text PRIMARY KEY,
  definition text NOT NULL,
  saved_at   timestamptz NOT NULL DEFAULT now()
);
INSERT INTO governance.simbis_temp_views (view_name, definition)
SELECT v, pg_get_viewdef(v::regclass, true)
FROM unnest(array['staging.simbis_visits', 'staging.simbis_lab_results', 'staging.simbis_medications']) AS v
ON CONFLICT (view_name) DO UPDATE SET definition = excluded.definition, saved_at = now();
-- simbis-temp.sh recreates the views as their owner, hdw_owner, so that role reads both sets of definitions.
GRANT SELECT ON governance.simbis_original_views, governance.simbis_temp_views TO hdw_owner;
