-- 037 SIMBIS slice 7: medications and prescriptions.
-- Medications reuse the drug products (034); prescriptions come from ipmedicine_prescription. Drug coding via the
-- crosswalk (034, left join); sensitivity from the drug name (033). Dispense deferred. Additive. DRAFT.

SET ROLE hdw_owner;

CREATE TABLE IF NOT EXISTS staging.simbis_ipmedicine_prescription (
  rx_key text PRIMARY KEY, patientcode text NOT NULL, visitcode text, itemcode text, dosage_text text,
  quantity numeric, duration_days integer, prescribed_at timestamptz, status text, location_code text,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());
GRANT SELECT, INSERT, UPDATE ON staging.simbis_ipmedicine_prescription TO hdw_loader;

-- Medication (dose form / route) for each SIMBIS drug product.
CREATE OR REPLACE VIEW staging.simbis_medications AS
SELECT 'SMB-' || itemcode AS product_id, nullif(trim(unit),'') AS dose_form, null::text AS route
FROM staging.simbis_product WHERE product_type = 'drug';

CREATE OR REPLACE VIEW staging.simbis_medication_requests AS
SELECT 'simbis:rx:' || p.rx_key AS prescription_id, p.patientcode, 'simbis:' || p.visitcode AS encounter_id,
       case when nullif(trim(p.location_code),'') is not null then 'SMB-'||p.location_code end AS facility_id,
       null::text AS prescriber_provider_id, 'SMB-' || p.itemcode AS product_id,
       nullif(trim(p.dosage_text),'') AS dosage_text, p.quantity, p.duration_days, null::text AS reason_icd10,
       p.prescribed_at, nullif(trim(p.status),'') AS status, 'N'::char(1) AS confidentiality,
       array_to_string(governance.sensitivity_labels('drug-name',
           (SELECT itemname FROM staging.simbis_product sp WHERE sp.itemcode = p.itemcode AND sp.product_type='drug' LIMIT 1)), ',') AS sensitivity,
       p.updated_at AS source_recorded_at
FROM staging.simbis_ipmedicine_prescription p;

GRANT SELECT ON staging.simbis_medications, staging.simbis_medication_requests TO hdw_loader, hdw_owner;
RESET ROLE;

-- Deferred: medication_dispense (issue records); ingredients; prescriber linkage; dose/frequency structured parse.
