-- 048 held_back: one place to see every SIMBIS row the build left out, and why. Views only; nothing is copied or changed.
-- Owner-only on purpose: these show row-level clinical and billing records and patient codes. No grant to hdw_bi, hdw_api
-- or hdw_ml, and the schema is not in the data catalogue, so the API, Superset and the ML zone cannot read it.
-- Read with:  docker exec -it hdw-warehouse-1 psql -U postgres -d hdw   then   select * from held_back.summary;
-- Remove with:  DROP SCHEMA held_back CASCADE;
SET ROLE hdw_owner;
CREATE SCHEMA IF NOT EXISTS held_back;

-- 1. Lab results with no interpretation. 'reason' says which kind, so each can be fixed on its own.
CREATE OR REPLACE VIEW held_back.lab_result AS
SELECT r.result_id, r.order_id, r.test_code, r.value_num, r.value_text, r.unit, r.ref_low, r.ref_high, r.resulted_at,
       CASE WHEN r.value_num IS NOT NULL AND (r.ref_low IS NULL AND r.ref_high IS NULL)
              THEN 'number, but no reference range to compare it with'
            WHEN r.value_text IS NOT NULL AND r.value_num IS NULL
              THEN 'text value not in the known positive/negative word list'
            WHEN r.value_num IS NULL AND r.value_text IS NULL THEN 'no value recorded'
            ELSE 'other' END AS reason
FROM staging.simbis_lab_results r
WHERE r.interpretation IS NULL;

-- Unique text values among the held-back lab results, most common first (add the word to the list to bring them in).
CREATE OR REPLACE VIEW held_back.lab_result_text_values AS
SELECT lower(btrim(value_text)) AS value_text, count(*) AS results, count(DISTINCT test_code) AS tests
FROM held_back.lab_result WHERE reason LIKE 'text value%' GROUP BY 1 ORDER BY 2 DESC;

-- Held-back numbers grouped by test and unit: these need a reference range for that test.
CREATE OR REPLACE VIEW held_back.lab_result_numeric_no_range AS
SELECT test_code, unit, count(*) AS results, min(value_num) AS min_value, max(value_num) AS max_value
FROM held_back.lab_result WHERE reason LIKE 'number,%' GROUP BY 1, 2 ORDER BY 3 DESC;

-- 2. Bills whose patient code is not in the identity register.
CREATE OR REPLACE VIEW held_back.invoice_no_patient AS
SELECT i.invoice_id, i.patientcode, i.facility_id, i.issued_at, i.total, i.currency, i.status
FROM staging.simbis_invoices i
WHERE NOT EXISTS (SELECT 1 FROM core.patient_identifier pi
                   WHERE pi.source_system = 'simbis' AND pi.source_patient_id = i.patientcode);

-- 3. Lab/radiology orders: no visit (so no facility), or no item code (names no test).
CREATE OR REPLACE VIEW held_back.order_held AS
SELECT o.kind, o.order_id, o.patientcode, o.encounter_id, o.test_code, o.ordered_at, o.status,
       CASE WHEN o.test_code IS NULL THEN 'no item code (names no test)'
            ELSE 'visit is not an encounter (no facility)' END AS reason
FROM (SELECT 'lab' AS kind, order_id, patientcode, encounter_id, test_code, ordered_at, status FROM staging.simbis_lab_orders
      UNION ALL
      SELECT 'radiology', order_id, patientcode, encounter_id, test_code, ordered_at, status FROM staging.simbis_radiology_orders) o
WHERE o.test_code IS NULL
   OR NOT EXISTS (SELECT 1 FROM core.encounter e WHERE e.encounter_id = o.encounter_id);

-- 4. Outpatient diagnoses whose visit did not come through.
CREATE OR REPLACE VIEW held_back.diagnosis_no_visit AS
SELECT d.diagnosis_id, d.encounter_id, d.icd10_code, d.rank, d.recorded_at
FROM staging.simbis_visit_diagnoses d
WHERE NOT EXISTS (SELECT 1 FROM clinical_outpatient.visit v WHERE v.encounter_id = d.encounter_id);

-- 5. Rows KEPT but changed: doctor left blank, location placeholder.
CREATE OR REPLACE VIEW held_back.visit_kept_with_gap AS
SELECT v.visitcode, v.patientcode, v.department, v.provider_code, v.facility_id, v.started_at,
       CASE WHEN v.facility_id = 'SMB-UNKNOWN' THEN 'kept on placeholder SMB-UNKNOWN: location not worked out'
            ELSE 'kept, doctor left blank: doctor code not in the SIMBIS doctor list' END AS reason
FROM staging.simbis_visits v
WHERE v.facility_id = 'SMB-UNKNOWN'
   OR (v.provider_code IS NOT NULL AND NOT EXISTS (SELECT 1 FROM core.provider p WHERE p.provider_id = v.provider_code));

-- 6. Rows dropped because the patient code is not in the identity register, per source table.
CREATE OR REPLACE VIEW held_back.no_patient_register AS
SELECT s.source, s.row_key, s.patientcode
FROM (SELECT 'visits' AS source, visitcode AS row_key, patientcode FROM staging.simbis_visits
      UNION ALL SELECT 'admissions', encounter_id, patientcode FROM staging.simbis_admissions
      UNION ALL SELECT 'claims', claim_id, patientcode FROM staging.simbis_claims
      UNION ALL SELECT 'coverages', coverage_id, patientcode FROM staging.simbis_coverages
      UNION ALL SELECT 'medication_requests', prescription_id, patientcode FROM staging.simbis_medication_requests
      UNION ALL SELECT 'lab_orders', order_id, patientcode FROM staging.simbis_lab_orders
      UNION ALL SELECT 'radiology_orders', order_id, patientcode FROM staging.simbis_radiology_orders) s
WHERE NOT EXISTS (SELECT 1 FROM core.patient_identifier pi
                   WHERE pi.source_system = 'simbis' AND pi.source_patient_id = s.patientcode);

-- Everything at a glance: what was held back, why, how many, and which view lists the rows.
CREATE OR REPLACE VIEW held_back.summary AS
SELECT 'lab result' AS what, reason, count(*) AS source_rows, 'held_back.lab_result' AS see FROM held_back.lab_result GROUP BY reason
UNION ALL SELECT 'bill', 'patient code not in the identity register', count(*), 'held_back.invoice_no_patient' FROM held_back.invoice_no_patient
UNION ALL SELECT 'lab/radiology order', reason, count(*), 'held_back.order_held' FROM held_back.order_held GROUP BY reason
UNION ALL SELECT 'diagnosis', 'its visit did not come through', count(*), 'held_back.diagnosis_no_visit' FROM held_back.diagnosis_no_visit
UNION ALL SELECT 'visit (kept)', reason, count(*), 'held_back.visit_kept_with_gap' FROM held_back.visit_kept_with_gap GROUP BY reason
UNION ALL SELECT source, 'patient code not in the identity register', count(*), 'held_back.no_patient_register' FROM held_back.no_patient_register GROUP BY source;

REVOKE ALL ON SCHEMA held_back FROM PUBLIC;
