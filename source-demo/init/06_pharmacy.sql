-- Whiteboard stage 3: pharmacy. Medicines with their molecules and strengths, prescriptions from the EHR, dispensing
-- from the ERP's pharmacy module, and stock-outs that dispensing runs into.
-- Fictional data. Runs after 05 on a new volume. Safe to re-run on an existing demo source (it regenerates its own rows):
--   docker compose exec -T source-ehr psql -U postgres -d source -v ON_ERROR_STOP=1 -f /docker-entrypoint-initdb.d/06_pharmacy.sql
-- Random draws are taken per row in MATERIALIZED steps (see 05 for why).
BEGIN;

-- Medicines: five more on the list, and dose form and route for every medicine -----------------------------
ALTER TABLE erp.items ADD COLUMN IF NOT EXISTS dose_form text,
                      ADD COLUMN IF NOT EXISTS route text;
INSERT INTO erp.items (item_code, name, category, atc, unit, price) VALUES
  ('D011', 'Tenofovir/lamivudine/dolutegravir 300/300/50 mg tablets', 'drug', 'J05AR27', 'pack', 9.00),
  ('D012', 'Fluoxetine 20 mg capsules', 'drug', 'N06AB03', 'pack', 3.20),
  ('D013', 'Rifampicin/isoniazid/pyrazinamide/ethambutol tablets', 'drug', 'J04AM06', 'pack', 6.50),
  ('D014', 'Furosemide 40 mg tablets', 'drug', 'C03CA01', 'pack', 2.00),
  ('D015', 'Ferrous sulfate/folic acid tablets', 'drug', 'B03AD03', 'pack', 1.50)
ON CONFLICT (item_code) DO NOTHING;
UPDATE erp.items i SET dose_form = f.dose_form, route = f.route
FROM (VALUES ('D001', 'tablet', 'oral'), ('D002', 'capsule', 'oral'), ('D003', 'tablet', 'oral'), ('D004', 'tablet', 'oral'),
             ('D005', 'tablet', 'oral'), ('D006', 'powder for injection', 'intravenous'), ('D007', 'oral powder', 'oral'),
             ('D008', 'inhalation aerosol', 'inhalation'), ('D009', 'capsule', 'oral'), ('D010', 'solution for injection', 'subcutaneous'),
             ('D011', 'tablet', 'oral'), ('D012', 'capsule', 'oral'), ('D013', 'tablet', 'oral'), ('D014', 'tablet', 'oral'),
             ('D015', 'tablet', 'oral')) AS f(item_code, dose_form, route)
WHERE i.item_code = f.item_code;

-- Molecule information: active ingredients and strength per unit (combinations list each ingredient).
CREATE TABLE IF NOT EXISTS erp.item_ingredients (
  item_code      text NOT NULL REFERENCES erp.items,
  ingredient     text NOT NULL,          -- International Nonproprietary Name
  strength_value numeric(10, 3) NOT NULL,
  strength_unit  text NOT NULL,
  PRIMARY KEY (item_code, ingredient));
DELETE FROM erp.item_ingredients;
INSERT INTO erp.item_ingredients (item_code, ingredient, strength_value, strength_unit) VALUES
  ('D001', 'paracetamol', 500, 'mg'), ('D002', 'amoxicillin', 500, 'mg'),
  ('D003', 'artemether', 20, 'mg'), ('D003', 'lumefantrine', 120, 'mg'),
  ('D004', 'metformin', 500, 'mg'), ('D005', 'amlodipine', 5, 'mg'), ('D006', 'ceftriaxone', 1, 'g'),
  ('D007', 'sodium chloride', 2.6, 'g/L'), ('D007', 'glucose', 13.5, 'g/L'), ('D007', 'potassium chloride', 1.5, 'g/L'),
  ('D007', 'trisodium citrate', 2.9, 'g/L'),
  ('D008', 'salbutamol', 100, 'microgram/dose'), ('D009', 'omeprazole', 20, 'mg'), ('D010', 'insulin human', 100, 'IU/mL'),
  ('D011', 'tenofovir disoproxil', 300, 'mg'), ('D011', 'lamivudine', 300, 'mg'), ('D011', 'dolutegravir', 50, 'mg'),
  ('D012', 'fluoxetine', 20, 'mg'),
  ('D013', 'rifampicin', 150, 'mg'), ('D013', 'isoniazid', 75, 'mg'), ('D013', 'pyrazinamide', 400, 'mg'),
  ('D013', 'ethambutol', 275, 'mg'),
  ('D014', 'furosemide', 40, 'mg'), ('D015', 'ferrous sulfate', 200, 'mg'), ('D015', 'folic acid', 0.4, 'mg');

-- Stock: monthly snapshots for the new medicines, and a few months out of stock for every medicine.
-- Stock-outs are chosen by a hash, not by random(), so re-running the script changes nothing.
INSERT INTO erp.stock_levels (facility_code, item_code, as_of, on_hand, reorder_point)
SELECT s.facility_code, i.item_code, s.as_of, 50 + abs(hashtext(s.facility_code || i.item_code || s.as_of)) % 400, 80
FROM (SELECT DISTINCT facility_code, as_of FROM erp.stock_levels) s
CROSS JOIN erp.items i
WHERE i.item_code IN ('D011', 'D012', 'D013', 'D014', 'D015')
ON CONFLICT (facility_code, item_code, as_of) DO NOTHING;
UPDATE erp.stock_levels sl SET on_hand = 0
FROM erp.items i
WHERE i.item_code = sl.item_code AND i.category = 'drug' AND sl.on_hand <> 0
  AND abs(hashtext('stockout' || sl.facility_code || sl.item_code || sl.as_of)) % 20 = 0;

-- Prescriptions (EHR) ----------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS ehr.prescriptions (
  prescription_no text PRIMARY KEY,
  patient_no      text NOT NULL REFERENCES ehr.patients,
  encounter_ref   text NOT NULL,
  encounter_type  text NOT NULL,       -- IP | OP
  facility_code   text NOT NULL REFERENCES ehr.facilities,
  prescriber      text REFERENCES ehr.providers,
  item_code       text NOT NULL,       -- the ERP item code
  dose_text       text NOT NULL,
  qty             numeric(10, 2) NOT NULL,
  duration_days   int,
  reason_icd10    text,
  prescribed_at   timestamptz NOT NULL,
  status          text NOT NULL,       -- completed | cancelled
  confidentiality char(1) NOT NULL DEFAULT 'N',
  sensitivity     text NOT NULL DEFAULT '',
  updated_at      timestamptz NOT NULL DEFAULT now());
DELETE FROM ehr.prescriptions;

WITH enc AS (
  SELECT 'IP' AS typ, a.admission_no AS ref, a.patient_no, a.facility_code, a.attending_provider AS prescriber,
         a.admitted_at AS at, d.icd10
  FROM ehr.admissions a JOIN ehr.admission_diagnoses d USING (admission_no) WHERE a.status <> 'cancelled'
  UNION ALL
  SELECT 'OP', v.visit_no, v.patient_no, v.facility_code, v.provider_code, coalesce(v.arrived_at, v.scheduled_at), d.icd10
  FROM ehr.visits v JOIN ehr.visit_diagnoses d USING (visit_no) WHERE v.status IN ('arrived', 'finished')
), rules (icd_prefix, setting, item_code, chance, dose_text, qty, duration_days, sensitivity) AS (VALUES
  ('J18', 'OP', 'D002', 0.85, '500 mg three times daily', 2, 7, ''),
  ('J18', 'IP', 'D006', 0.85, '1 g intravenously once daily', 5, 5, ''),
  ('B54', '*',  'D003', 0.95, '4 tablets twice daily', 1, 3, ''),
  ('E11', '*',  'D004', 0.90, '500 mg twice daily with meals', 2, 30, ''),
  ('E11', '*',  'D010', 0.20, 'As per sliding scale', 1, 30, ''),
  ('I10', '*',  'D005', 0.85, '5 mg once daily', 1, 30, ''),
  ('A09', '*',  'D007', 0.90, '1 sachet in 1 litre of water after each loose stool', 4, 3, ''),
  ('J45', '*',  'D008', 0.85, '2 puffs when needed', 1, 30, ''),
  ('K35', 'IP', 'D006', 0.80, '1 g intravenously once daily', 3, 3, ''),
  ('N39', '*',  'D002', 0.80, '500 mg three times daily', 2, 5, ''),
  ('B20', '*',  'D011', 0.90, '1 tablet once daily', 1, 30, 'HIV'),
  ('F32', '*',  'D012', 0.80, '20 mg once daily', 1, 30, 'PSY'),
  ('A15', '*',  'D013', 0.90, 'Tablets by body weight once daily', 2, 60, ''),
  ('I50', '*',  'D014', 0.85, '40 mg once daily', 1, 30, ''),
  ('O80', '*',  'D015', 0.80, '1 tablet once daily', 1, 30, ''),
  ('O80', '*',  'D001', 0.50, '1 g four times daily when needed', 1, 5, ''),
  ('S72', '*',  'D001', 0.90, '1 g four times daily', 2, 7, ''),
  ('K35', '*',  'D001', 0.70, '1 g four times daily when needed', 1, 5, '')
), drawn AS MATERIALIZED (
  SELECT DISTINCT ON (e.ref, r.item_code) e.*, r.item_code, r.chance, r.dose_text, r.qty, r.duration_days, r.sensitivity,
         random() AS draw, random() AS r_lag, random() AS r_status
  FROM enc e JOIN rules r ON e.icd10 LIKE r.icd_prefix || '%' AND r.setting IN ('*', e.typ)
)
INSERT INTO ehr.prescriptions (prescription_no, patient_no, encounter_ref, encounter_type, facility_code, prescriber, item_code,
                               dose_text, qty, duration_days, reason_icd10, prescribed_at, status, confidentiality, sensitivity)
SELECT 'RX-' || ref || '-' || item_code, patient_no, ref, typ, facility_code, prescriber, item_code, dose_text, qty,
       duration_days, icd10, at + make_interval(mins => 10 + floor(r_lag * CASE typ WHEN 'IP' THEN 600 ELSE 50 END)::int),
       CASE WHEN r_status < 0.03 THEN 'cancelled' ELSE 'completed' END,
       CASE WHEN sensitivity <> '' THEN 'R' ELSE 'N' END, sensitivity
FROM drawn WHERE draw < chance;

-- Dispensing (ERP pharmacy module) ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS erp.dispenses (
  dispense_no     text PRIMARY KEY,
  prescription_no text NOT NULL,
  item_code       text NOT NULL REFERENCES erp.items,
  facility_code   text NOT NULL,
  qty             numeric(10, 2) NOT NULL,
  dispensed_at    timestamptz NOT NULL,
  status          text NOT NULL,      -- completed | partial | not_dispensed (out of stock)
  unit_cost       numeric(12, 2) NOT NULL);
DELETE FROM erp.dispenses;

-- A prescription is dispensed unless its facility had none of the medicine in stock that month.
WITH rx AS MATERIALIZED (
  SELECT p.*, i.price, random() AS r_partial, random() AS r_wait,
         EXISTS (SELECT 1 FROM erp.stock_levels sl
                  WHERE sl.facility_code = p.facility_code AND sl.item_code = p.item_code
                    AND sl.as_of = date_trunc('month', p.prescribed_at)::date AND sl.on_hand <= 0) AS out_of_stock
  FROM ehr.prescriptions p JOIN erp.items i ON i.item_code = p.item_code
  WHERE p.status = 'completed'
)
INSERT INTO erp.dispenses (dispense_no, prescription_no, item_code, facility_code, qty, dispensed_at, status, unit_cost)
SELECT 'DSP-' || substr(prescription_no, 4), prescription_no, item_code, facility_code,
       CASE WHEN out_of_stock THEN 0 WHEN r_partial < 0.06 THEN greatest(1, floor(qty / 2)) ELSE qty END,
       prescribed_at + make_interval(mins => 5 + floor(r_wait * 115)::int),
       CASE WHEN out_of_stock THEN 'not_dispensed' WHEN r_partial < 0.06 THEN 'partial' ELSE 'completed' END,
       price
FROM rx;

GRANT SELECT ON ALL TABLES IN SCHEMA ehr, billing, erp, lis TO debezium;
COMMIT;
