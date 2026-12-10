-- 052 rejected_rows: one view listing every value the pipeline refused, blanked or warned about, with the table, the column,
-- the value, and the rule it broke. Read-only view over existing data; nothing is copied, changed or granted beyond hdw_bi.
--
-- De-identification: patient and visit codes are NEVER shown. They appear only as keyed-hash pseudonyms made by
-- governance.research_id() and governance.stay_key() (the same ones the ML zone uses; one-way without the warehouse key),
-- so the same patient shows as the same token on every row. Dates are cut to the month. Rows tagged sensitive (HIV, mental health,
-- and so on) or confidential, and diagnosis codes or tests that match those rules, are NOT listed: they are counted in a single suppressed line per reason. Free-text lab values are
-- cut to 60 characters. The dashboard is Admin-only (no role domain lists "pipeline").
-- Rollback:  db/rollback/052_rejected_rows_down.sql
SET ROLE hdw_owner;

-- Computed once per pipeline run into an owner-only materialized view (refreshed by record_published), because the pseudonym and
-- sensitivity functions need the governance schema, which Superset's login (hdw_bi) must not be able to use. The mart view only reads it.
CREATE MATERIALIZED VIEW audit.rejected_rows_mv AS
WITH lab AS (
  SELECT r.result_id, r.value_num, r.value_text, r.unit, r.ref_low, r.ref_high, r.resulted_at, r.test_code,
         o.patientcode, o.encounter_id,
         (coalesce(o.confidentiality, 'N') <> 'N' OR coalesce(o.sensitivity, '') <> '') AS sensitive,
         CASE WHEN r.value_num IS NOT NULL AND r.ref_low IS NULL AND r.ref_high IS NULL THEN 1
              WHEN r.value_text IS NOT NULL AND r.value_num IS NULL THEN 2
              WHEN r.value_num IS NULL AND r.value_text IS NULL THEN 3 END AS kind
    FROM staging.simbis_lab_results r
    LEFT JOIN staging.simbis_lab_orders o ON o.order_id = r.order_id
   WHERE r.interpretation IS NULL
), visit AS (
  SELECT v.visitcode, v.patientcode, v.department, v.provider_code, v.facility_id, v.started_at,
         (coalesce(v.confidentiality, 'N') <> 'N' OR coalesce(v.sensitivity, '') <> '') AS sensitive
    FROM staging.simbis_visits v
   WHERE v.facility_id = 'SMB-UNKNOWN'
      OR (v.provider_code IS NOT NULL AND NOT EXISTS (SELECT 1 FROM core.provider p WHERE p.provider_id = v.provider_code))
)
-- 1. Lab results the build could not interpret (left without N/H/L/POS/NEG)
SELECT 'staging.simbis_lab_results'::text AS source_table,
       CASE kind WHEN 1 THEN 'value_num' WHEN 2 THEN 'value_text' ELSE 'value_num, value_text' END AS source_column,
       CASE kind WHEN 1 THEN value_num::text WHEN 2 THEN left(lower(btrim(value_text)), 60) ELSE '(blank)' END AS rejected_value,
       CASE kind WHEN 1 THEN 'A number needs a reference range (ref_low / ref_high) to be rated H or L; this one has none'
                 WHEN 2 THEN 'Lab interpretation must be N, H, L, POS or NEG; this text is not in the positive/negative word list'
                 ELSE 'Lab interpretation must be N, H, L, POS or NEG; there is no value to rate' END AS rule_broken,
       'Row left out of the warehouse'::text AS outcome,
       'pipeline/dbt/models/build/diagnostics__lab_result.sql (where interpretation is not null); schema.yml interpretation: not_null, accepted_values'::text AS rule_location,
       governance.research_id(patientcode) AS patient_key, governance.stay_key(encounter_id) AS visit_key,
       test_code AS item, NULL::text AS facility, date_trunc('month', resulted_at)::date AS month,
       concat_ws(' ', 'unit:', unit, 'range:', ref_low::text, '-', ref_high::text) AS context, 1::bigint AS row_count
  FROM lab WHERE NOT sensitive
UNION ALL
SELECT 'staging.simbis_lab_results', 'value_num, value_text', '(sensitive-tagged results not listed)',
       'Lab interpretation missing', 'Counted only: sensitive or confidential tests are never listed',
       'governance.sensitivity_labels', NULL, NULL, NULL, NULL, NULL, 'suppressed', count(*)
  FROM lab WHERE sensitive HAVING count(*) > 0
UNION ALL
-- 2. Bills whose patient is not in the identity register (bill left out)
SELECT 'staging.simbis_invoices', 'patientcode', '(patient code not in the identity register)',
       'Every bill must belong to a registered patient (core.patient_identifier); this one does not',
       'Row left out of the warehouse', 'pipeline/dbt/models/build/finance__invoice.sql (patient must be in core.patient_identifier)',
       governance.research_id(i.patientcode), NULL, NULL, i.facility_id, date_trunc('month', i.issued_at)::date,
       concat_ws(' ', 'total:', i.total::text, i.currency, 'status:', i.status), 1
  FROM staging.simbis_invoices i
 WHERE NOT EXISTS (SELECT 1 FROM core.patient_identifier pi WHERE pi.source_system = 'simbis' AND pi.source_patient_id = i.patientcode)
UNION ALL
-- 3. Lab / radiology orders with no item code, or whose visit did not come through
SELECT s.source_table, CASE WHEN s.test_code IS NULL THEN 'test_code' ELSE 'encounter_id' END,
       CASE WHEN s.test_code IS NULL THEN '(blank)' ELSE '(visit is not an encounter)' END,
       CASE WHEN s.test_code IS NULL THEN 'An order must name a test (item code); this one does not'
            ELSE 'An order must belong to a visit that became an encounter (gives the facility); this one does not' END,
       'Row left out of the warehouse', 'pipeline/dbt/models/build/diagnostics__service_request.sql; schema.yml test_code not_null, encounter_id relationships',
       governance.research_id(s.patientcode), governance.stay_key(s.encounter_id), s.test_code, NULL, date_trunc('month', s.ordered_at)::date,
       concat_ws(' ', 'status:', s.status), 1
  FROM (SELECT 'staging.simbis_lab_orders' AS source_table, patientcode, encounter_id, test_code, ordered_at, status, confidentiality, sensitivity FROM staging.simbis_lab_orders
        UNION ALL SELECT 'staging.simbis_radiology_orders', patientcode, encounter_id, test_code, ordered_at, status, confidentiality, sensitivity FROM staging.simbis_radiology_orders) s
 WHERE (s.test_code IS NULL OR NOT EXISTS (SELECT 1 FROM core.encounter e WHERE e.encounter_id = s.encounter_id))
   AND coalesce(s.confidentiality, 'N') = 'N' AND coalesce(s.sensitivity, '') = ''
UNION ALL
-- 4. Diagnoses whose visit did not come through (diagnosis left out)
SELECT 'staging.simbis_visit_diagnoses', 'encounter_id', '(visit did not come through)',
       'A diagnosis must belong to a visit in clinical_outpatient.visit; this one does not',
       'Row left out of the warehouse', 'schema.yml clinical_outpatient__diagnosis: encounter_id relationships (warn)',
       NULL, governance.stay_key(d.encounter_id), d.icd10_code, NULL, date_trunc('month', d.recorded_at)::date, NULL, 1
  FROM staging.simbis_visit_diagnoses d
 WHERE NOT EXISTS (SELECT 1 FROM clinical_outpatient.visit v WHERE v.encounter_id = d.encounter_id)
   AND cardinality(governance.sensitivity_labels('icd10', d.icd10_code)) = 0
UNION ALL
-- 5. Visits kept, but the doctor blanked or the location set to a placeholder
SELECT 'staging.simbis_visits', CASE WHEN facility_id = 'SMB-UNKNOWN' THEN 'facility_id' ELSE 'provider_code' END,
       CASE WHEN facility_id = 'SMB-UNKNOWN' THEN facility_id ELSE provider_code END,
       CASE WHEN facility_id = 'SMB-UNKNOWN' THEN 'A visit needs a known location; none could be worked out, so a placeholder was used'
            ELSE 'A visit doctor must be in the doctor list (core.provider); this code is not, so the doctor was left blank' END,
       'Visit kept, field blanked or placeholder', 'schema.yml clinical_outpatient__visit: provider_id relationships (warn)',
       governance.research_id(patientcode), governance.stay_key(visitcode), department, facility_id, date_trunc('month', started_at)::date, NULL, 1
  FROM visit WHERE NOT sensitive
UNION ALL
-- 6. Rows dropped because the patient code is not in the identity register, per source table
SELECT 'staging.simbis_' || s.source, 'patientcode', '(patient code not in the identity register)',
       'Every row must belong to a registered patient (core.patient_identifier); this one does not',
       'Row left out of the warehouse', 'identity register (mpi.sync) then build model for ' || s.source,
       governance.research_id(s.patientcode), NULL, NULL, NULL, NULL, NULL, 1
  FROM (SELECT 'visits' AS source, patientcode FROM staging.simbis_visits
        UNION ALL SELECT 'admissions', patientcode FROM staging.simbis_admissions
        UNION ALL SELECT 'claims', patientcode FROM staging.simbis_claims
        UNION ALL SELECT 'coverages', patientcode FROM staging.simbis_coverages
        UNION ALL SELECT 'medication_requests', patientcode FROM staging.simbis_medication_requests
        UNION ALL SELECT 'lab_orders', patientcode FROM staging.simbis_lab_orders
        UNION ALL SELECT 'radiology_orders', patientcode FROM staging.simbis_radiology_orders) s
 WHERE NOT EXISTS (SELECT 1 FROM core.patient_identifier pi WHERE pi.source_system = 'simbis' AND pi.source_patient_id = s.patientcode)
UNION ALL
-- 7. Published but warned: diagnosis ICD-10 code not in the code list (rule severity: warn)
SELECT 'clinical_outpatient.diagnosis', 'icd10_code', d.icd10_code,
       'An ICD-10 code should exist in core.code_set (warning only: the row is published)',
       'Row kept, rule warned', 'schema.yml clinical_outpatient__diagnosis: icd10_code relationships to core__code_set (warn)',
       NULL, governance.stay_key(d.encounter_id), d.icd10_code, NULL, date_trunc('month', d.recorded_at)::date, NULL, 1
  FROM clinical_outpatient.diagnosis d
  JOIN clinical_outpatient.visit v ON v.encounter_id = d.encounter_id
 WHERE NOT EXISTS (SELECT 1 FROM core.code_set c WHERE c.code = d.icd10_code)
   AND coalesce(v.confidentiality, 'N') = 'N' AND cardinality(coalesce(v.sensitivity, '{}')) = 0
   AND cardinality(governance.sensitivity_labels('icd10', d.icd10_code)) = 0
WITH DATA;
REVOKE ALL ON audit.rejected_rows_mv FROM PUBLIC;
CREATE INDEX rejected_rows_mv_table_idx ON audit.rejected_rows_mv (source_table, source_column);

CREATE OR REPLACE VIEW mart.rejected_rows AS SELECT * FROM audit.rejected_rows_mv;

-- Only Superset's read login. Revoke the mart-wide default so the API and ML zone cannot read it.
REVOKE ALL ON mart.rejected_rows FROM PUBLIC, hdw_api, hdw_ml;
GRANT SELECT ON mart.rejected_rows TO hdw_bi;
