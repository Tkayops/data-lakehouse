-- 036 SIMBIS slice 5: lab tests, lab results, and radiology reports.
-- Each lab result is modelled as its own order + result (SIMBIS does not separate them). LOINC comes from the
-- crosswalk (034) by left join (null until mapped); sensitivity from the test name (033). Additive. DRAFT.

SET ROLE hdw_owner;

CREATE TABLE IF NOT EXISTS staging.simbis_lab_tests (
  item_code text PRIMARY KEY, item_name text, lab_department text, reference_unit text, reference_range text,
  critical_low numeric, critical_high numeric,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE IF NOT EXISTS staging.simbis_resultentry_lab (
  row_key text PRIMARY KEY, patientcode text NOT NULL, patientvisitcode text, itemcode text, itemname text,
  resultvalue text, unit text, referencerange text, sampleid text, resultstatus text, ordered_at timestamptz,
  resulted_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE IF NOT EXISTS staging.simbis_resultentry_radiology (
  row_key text PRIMARY KEY, patientcode text NOT NULL, patientvisitcode text, itemcode text, itemname text,
  report_text text, status text, ordered_at timestamptz, issued_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

GRANT SELECT, INSERT, UPDATE ON staging.simbis_lab_tests, staging.simbis_resultentry_lab,
  staging.simbis_resultentry_radiology TO hdw_loader;

-- A number if the text is purely numeric, else null (free-text results like "Positive" keep only value_text).
CREATE OR REPLACE FUNCTION staging.simbis_num(t text) RETURNS numeric
  LANGUAGE sql IMMUTABLE AS $$ SELECT CASE WHEN nullif(trim(t),'') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN trim(t)::numeric END $$;

-- Test definitions.
CREATE OR REPLACE VIEW staging.simbis_test_definitions AS
SELECT 'SMB-' || item_code AS test_code, nullif(trim(item_name),'') AS display, nullif(trim(lab_department),'') AS category,
       null::text AS panel_code, nullif(trim(reference_unit),'') AS unit, critical_low AS ref_low, critical_high AS ref_high,
       null::text AS result_kind, nullif(trim(lab_department),'') AS section,
       (governance.sensitivity_labels('lab-name', item_name))[1] AS sensitive_tag
FROM staging.simbis_lab_tests;

-- Lab orders (one per result) and results. ref_low/high parsed from "low-high" when both numeric.
CREATE OR REPLACE VIEW staging.simbis_lab_orders AS
SELECT 'simbis:lab:' || row_key AS order_id, patientcode, 'simbis:' || patientvisitcode AS encounter_id,
       'SMB-' || itemcode AS test_code, ordered_at, nullif(trim(resultstatus),'') AS status,
       'N'::char(1) AS confidentiality,
       array_to_string(governance.sensitivity_labels('lab-name', itemname), ',') AS sensitivity,
       updated_at AS source_recorded_at
FROM staging.simbis_resultentry_lab;

CREATE OR REPLACE VIEW staging.simbis_lab_results AS
SELECT 'simbis:labr:' || row_key AS result_id, 'simbis:lab:' || row_key AS order_id, 'SMB-' || itemcode AS test_code,
       staging.simbis_num(resultvalue) AS value_num, nullif(trim(resultvalue),'') AS value_text, nullif(trim(unit),'') AS unit,
       staging.simbis_num(split_part(referencerange,'-',1)) AS ref_low,
       staging.simbis_num(split_part(referencerange,'-',2)) AS ref_high,
       null::text AS interpretation, resulted_at
FROM staging.simbis_resultentry_lab;

-- Radiology: order (one per report) + diagnostic report.
CREATE OR REPLACE VIEW staging.simbis_radiology_orders AS
SELECT 'simbis:rad:' || row_key AS order_id, patientcode, 'simbis:' || patientvisitcode AS encounter_id,
       'SMB-' || itemcode AS test_code, ordered_at, nullif(trim(status),'') AS status,
       'N'::char(1) AS confidentiality, ''::text AS sensitivity, updated_at AS source_recorded_at
FROM staging.simbis_resultentry_radiology;

CREATE OR REPLACE VIEW staging.simbis_diagnostic_reports AS
SELECT 'simbis:rep:' || row_key AS report_id, 'simbis:rad:' || row_key AS order_id, 'imaging'::text AS report_type,
       null::text AS section, nullif(trim(status),'') AS status, issued_at, nullif(trim(report_text),'') AS conclusion,
       'N'::char(1) AS confidentiality, ''::text AS sensitivity, updated_at AS source_recorded_at
FROM staging.simbis_resultentry_radiology;

GRANT SELECT ON staging.simbis_test_definitions, staging.simbis_lab_orders, staging.simbis_lab_results,
  staging.simbis_radiology_orders, staging.simbis_diagnostic_reports TO hdw_loader, hdw_owner;
RESET ROLE;

-- Deferred: LOINC crosswalk population; result-value parsing for ranges/qualitative; panel grouping; radiology LOINC.
