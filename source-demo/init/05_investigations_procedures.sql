-- Whiteboard stage 2: investigations from a laboratory information system (schema lis), and from the EHR: operations
-- and other procedures, theatre bookings, discharge summaries, symptoms and advice.
-- Fictional data. Runs after 04 on a new volume. Safe to re-run on an existing demo source (it regenerates its own rows);
-- an existing connector must include schema lis first (pipeline/connect/source-ehr.json):
--   docker compose exec -T source-ehr psql -U postgres -d source -v ON_ERROR_STOP=1 -f /docker-entrypoint-initdb.d/05_investigations_procedures.sql
-- Random draws are taken per row in MATERIALIZED steps; in a WHERE clause, a join condition or a lateral subquery
-- PostgreSQL may evaluate random() once per table or cache it.
BEGIN;

-- Laboratory information system ---------------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS lis;
-- Publish the schema before any row is written, so change-data-capture sees every insert below.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication_namespace pn JOIN pg_namespace n ON n.oid = pn.pnnspid
                  JOIN pg_publication p ON p.oid = pn.pnpubid WHERE p.pubname = 'dbz_publication' AND n.nspname = 'lis') THEN
    ALTER PUBLICATION dbz_publication ADD TABLES IN SCHEMA lis;
  END IF;
END $$;

-- Orderable tests and their components: LOINC codes, units, reference ranges.
CREATE TABLE IF NOT EXISTS lis.tests (
  test_code     text PRIMARY KEY,
  display       text NOT NULL,
  category      text NOT NULL,          -- laboratory | imaging
  panel_code    text,                   -- the panel this component belongs to
  unit          text,
  ref_low       numeric(10, 2),
  ref_high      numeric(10, 2),
  result_kind   text NOT NULL,          -- panel | numeric | presence | narrative
  section       text NOT NULL,          -- performing department
  sensitive_tag text NOT NULL DEFAULT '');
CREATE TABLE IF NOT EXISTS lis.orders (
  order_no          text PRIMARY KEY,
  patient_no        text NOT NULL,
  encounter_ref     text NOT NULL,
  encounter_type    text NOT NULL,      -- IP | OP
  facility_code     text NOT NULL,
  ordering_provider text,
  test_code         text NOT NULL REFERENCES lis.tests,
  reason_icd10      text,
  ordered_at        timestamptz NOT NULL,
  priority          text NOT NULL,      -- routine | urgent | stat
  status            text NOT NULL,      -- completed | cancelled
  confidentiality   char(1) NOT NULL DEFAULT 'N',
  sensitivity       text NOT NULL DEFAULT '',
  updated_at        timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS lis.results (
  result_no   text PRIMARY KEY,
  order_no    text NOT NULL REFERENCES lis.orders ON DELETE CASCADE,
  test_code   text NOT NULL REFERENCES lis.tests,
  value_num   numeric(12, 2),
  value_text  text,
  unit        text,
  ref_low     numeric(10, 2),
  ref_high    numeric(10, 2),
  flag        text NOT NULL,          -- N normal | H high | L low | POS | NEG
  resulted_at timestamptz NOT NULL);
CREATE TABLE IF NOT EXISTS lis.reports (
  report_no       text PRIMARY KEY,
  order_no        text NOT NULL UNIQUE REFERENCES lis.orders ON DELETE CASCADE,
  report_type     text NOT NULL,      -- laboratory | imaging
  section         text NOT NULL,
  status          text NOT NULL,      -- final | amended | preliminary
  issued_at       timestamptz NOT NULL,
  conclusion      text,
  confidentiality char(1) NOT NULL DEFAULT 'N',
  sensitivity     text NOT NULL DEFAULT '',
  updated_at      timestamptz NOT NULL DEFAULT now());
-- Copies of records kept as evidence. The demo stores no files: the URI and checksum show where the original lives.
CREATE TABLE IF NOT EXISTS lis.documents (
  document_no  text PRIMARY KEY,
  report_no    text NOT NULL REFERENCES lis.reports ON DELETE CASCADE,
  doc_type     text NOT NULL,         -- scanned_report | electronic_report
  content_type text NOT NULL,
  storage_uri  text NOT NULL,
  sha256       text NOT NULL,
  size_bytes   bigint NOT NULL,
  ocr_status   text NOT NULL,         -- pending (scanned; OCR is planned) | not_needed
  created_at   timestamptz NOT NULL);

DELETE FROM lis.documents; DELETE FROM lis.results; DELETE FROM lis.reports; DELETE FROM lis.orders; DELETE FROM lis.tests;

INSERT INTO lis.tests (test_code, display, category, panel_code, unit, ref_low, ref_high, result_kind, section, sensitive_tag) VALUES
  ('58410-2', 'CBC panel - Blood by Automated count', 'laboratory', NULL, NULL, NULL, NULL, 'panel', 'Haematology', ''),
  ('718-7',   'Hemoglobin [Mass/volume] in Blood', 'laboratory', '58410-2', 'g/dL', 12, 17, 'numeric', 'Haematology', ''),
  ('6690-2',  'Leukocytes [#/volume] in Blood by Automated count', 'laboratory', '58410-2', '10*3/uL', 4, 11, 'numeric', 'Haematology', ''),
  ('777-3',   'Platelets [#/volume] in Blood by Automated count', 'laboratory', '58410-2', '10*3/uL', 150, 400, 'numeric', 'Haematology', ''),
  ('2345-7',  'Glucose [Mass/volume] in Serum or Plasma', 'laboratory', NULL, 'mg/dL', 70, 140, 'numeric', 'Biochemistry', ''),
  ('4548-4',  'Hemoglobin A1c/Hemoglobin.total in Blood', 'laboratory', NULL, '%', 4, 5.6, 'numeric', 'Biochemistry', ''),
  ('2160-0',  'Creatinine [Mass/volume] in Serum or Plasma', 'laboratory', NULL, 'mg/dL', 0.6, 1.3, 'numeric', 'Biochemistry', ''),
  ('70569-9', 'Plasmodium sp Ag [Presence] in Blood by Rapid immunoassay', 'laboratory', NULL, NULL, NULL, NULL, 'presence', 'Microbiology', ''),
  ('5799-2',  'Leukocyte esterase [Presence] in Urine by Test strip', 'laboratory', NULL, NULL, NULL, NULL, 'presence', 'Microbiology', ''),
  ('25836-8', 'HIV 1 RNA [#/volume] (viral load) in Serum or Plasma by NAA with probe detection', 'laboratory', NULL, 'copies/mL', 0, 200, 'numeric', 'Molecular laboratory', 'HIV'),
  ('36643-5', 'XR Chest 2 Views', 'imaging', NULL, NULL, NULL, NULL, 'narrative', 'Radiology', ''),
  ('11525-3', 'US Pelvis Fetus for pregnancy', 'imaging', NULL, NULL, NULL, NULL, 'narrative', 'Radiology', ''),
  ('24725-4', 'CT Head', 'imaging', NULL, NULL, NULL, NULL, 'narrative', 'Radiology', '');

-- Orders follow the diagnoses: a test is ordered for an encounter with a given chance per diagnosis.
WITH enc AS (
  SELECT 'IP' AS typ, a.admission_no AS ref, a.patient_no, a.facility_code, a.attending_provider AS provider,
         a.admitted_at AS at, d.icd10
  FROM ehr.admissions a JOIN ehr.admission_diagnoses d USING (admission_no) WHERE a.status <> 'cancelled'
  UNION ALL
  SELECT 'OP', v.visit_no, v.patient_no, v.facility_code, v.provider_code, coalesce(v.arrived_at, v.scheduled_at), d.icd10
  FROM ehr.visits v JOIN ehr.visit_diagnoses d USING (visit_no) WHERE v.status IN ('arrived', 'finished')
), rules (icd_prefix, test_code, chance) AS (VALUES
  ('J18', '58410-2', 0.90), ('J18', '36643-5', 0.60), ('B54', '70569-9', 0.95), ('B54', '58410-2', 0.50),
  ('E11', '2345-7', 0.90), ('E11', '4548-4', 0.50), ('B20', '25836-8', 0.80), ('B20', '58410-2', 0.40),
  ('N39', '5799-2', 0.90), ('O80', '58410-2', 0.80), ('O80', '11525-3', 0.70), ('I50', '2160-0', 0.80),
  ('I10', '2160-0', 0.50), ('S72', '58410-2', 0.70), ('S72', '24725-4', 0.10), ('A15', '36643-5', 0.70),
  ('A15', '58410-2', 0.50), ('A09', '58410-2', 0.30), ('K35', '58410-2', 0.90), ('J45', '36643-5', 0.20)
), drawn AS MATERIALIZED (
  SELECT DISTINCT ON (e.ref, r.test_code) e.*, r.test_code, r.chance,
         random() AS draw, random() AS r_lag, random() AS r_pri, random() AS r_status
  FROM enc e JOIN rules r ON e.icd10 LIKE r.icd_prefix || '%'
)
INSERT INTO lis.orders (order_no, patient_no, encounter_ref, encounter_type, facility_code, ordering_provider, test_code,
                        reason_icd10, ordered_at, priority, status, confidentiality, sensitivity)
SELECT 'LO-' || d.ref || '-' || replace(d.test_code, '-', ''), d.patient_no, d.ref, d.typ, d.facility_code, d.provider,
       d.test_code, d.icd10,
       d.at + make_interval(mins => floor(d.r_lag * CASE d.typ WHEN 'IP' THEN 1440 ELSE 240 END)::int),
       CASE WHEN d.typ = 'OP' THEN 'routine' WHEN d.r_pri < 0.10 THEN 'stat' WHEN d.r_pri < 0.40 THEN 'urgent' ELSE 'routine' END,
       CASE WHEN d.r_status < 0.04 THEN 'cancelled' ELSE 'completed' END,
       CASE WHEN t.sensitive_tag <> '' THEN 'R' ELSE 'N' END, t.sensitive_tag
FROM drawn d JOIN lis.tests t ON t.test_code = d.test_code
WHERE d.draw < d.chance;

-- Results: panels expand into their components. Abnormal values follow the reason for the test.
WITH comp AS (
  SELECT o.order_no, o.reason_icd10, o.ordered_at, o.priority, t.*
  FROM lis.orders o JOIN lis.tests t ON t.test_code = o.test_code
  WHERE o.status = 'completed' AND t.result_kind IN ('numeric', 'presence')
  UNION ALL
  SELECT o.order_no, o.reason_icd10, o.ordered_at, o.priority, t.*
  FROM lis.orders o JOIN lis.tests t ON t.panel_code = o.test_code
  WHERE o.status = 'completed'
), odds (test_code, icd_prefix, chance, direction) AS (VALUES
  ('2345-7', 'E11', 0.75, 'H'), ('4548-4', 'E11', 0.80, 'H'), ('25836-8', 'B20', 0.40, 'H'), ('2160-0', 'I50', 0.40, 'H'),
  ('2160-0', 'I10', 0.20, 'H'), ('6690-2', 'J18', 0.60, 'H'), ('6690-2', 'K35', 0.70, 'H'), ('6690-2', 'B54', 0.30, 'L'),
  ('718-7', 'O80', 0.25, 'L'), ('718-7', 'S72', 0.30, 'L'), ('718-7', 'B54', 0.35, 'L'), ('777-3', 'B54', 0.40, 'L'),
  ('70569-9', 'B54', 0.65, 'POS'), ('5799-2', 'N39', 0.75, 'POS')
), drawn AS MATERIALIZED (
  SELECT c.*, coalesce(od.chance, CASE c.result_kind WHEN 'presence' THEN 0.05 ELSE 0.07 END) AS p_abnormal,
         coalesce(od.direction, CASE c.result_kind WHEN 'presence' THEN 'POS' ELSE 'H' END) AS direction,
         random() AS r_abn, random() AS r_val, random() AS r_time
  FROM comp c LEFT JOIN odds od ON od.test_code = c.test_code AND c.reason_icd10 LIKE od.icd_prefix || '%'
), valued AS (
  SELECT d.*, d.r_abn < d.p_abnormal AS abnormal FROM drawn d
)
INSERT INTO lis.results (result_no, order_no, test_code, value_num, value_text, unit, ref_low, ref_high, flag, resulted_at)
SELECT order_no || '-' || replace(test_code, '-', ''), order_no, test_code,
       CASE WHEN result_kind <> 'numeric' THEN NULL
            WHEN test_code = '25836-8' THEN round((CASE WHEN abnormal THEN 1000 + r_val * 150000 ELSE r_val * 199 END)::numeric, 0)
            WHEN abnormal AND direction = 'H' THEN round((ref_high * (1.1 + r_val * 1.5))::numeric, 1)
            WHEN abnormal AND direction = 'L' THEN round((ref_low * (0.5 + r_val * 0.4))::numeric, 1)
            ELSE round((ref_low + r_val * (ref_high - ref_low))::numeric, 1) END,
       CASE WHEN result_kind = 'presence' THEN CASE WHEN abnormal THEN 'Positive' ELSE 'Negative' END END,
       unit, ref_low, ref_high,
       CASE WHEN result_kind = 'presence' THEN CASE WHEN abnormal THEN 'POS' ELSE 'NEG' END
            WHEN abnormal THEN direction ELSE 'N' END,
       ordered_at + make_interval(mins => CASE priority WHEN 'stat' THEN 30 + floor(r_time * 90)::int
                                                         ELSE 60 + floor(r_time * 1380)::int END)
FROM valued;

-- One report per completed order.
WITH o AS MATERIALIZED (
  SELECT o.*, t.category, t.section, random() AS r_status, random() AS r_finding, random() AS r_time
  FROM lis.orders o JOIN lis.tests t ON t.test_code = o.test_code WHERE o.status = 'completed'
)
INSERT INTO lis.reports (report_no, order_no, report_type, section, status, issued_at, conclusion, confidentiality, sensitivity)
SELECT 'RPT-' || substr(o.order_no, 4), o.order_no, o.category, o.section,
       CASE WHEN o.r_status < 0.03 THEN 'amended' WHEN o.r_status < 0.05 THEN 'preliminary' ELSE 'final' END,
       coalesce((SELECT max(r.resulted_at) FROM lis.results r WHERE r.order_no = o.order_no),
                o.ordered_at + make_interval(mins => 120 + floor(o.r_time * 2760)::int)),
       CASE WHEN o.category = 'laboratory' THEN
              CASE WHEN EXISTS (SELECT 1 FROM lis.results r WHERE r.order_no = o.order_no AND r.flag IN ('H', 'L', 'POS'))
                   THEN 'Abnormal result; see flagged values.' ELSE 'All results within reference range.' END
            WHEN o.test_code = '36643-5' AND o.reason_icd10 LIKE 'J18%' AND o.r_finding < 0.7 THEN 'Right lower lobe consolidation, consistent with pneumonia.'
            WHEN o.test_code = '36643-5' AND o.reason_icd10 LIKE 'A15%' AND o.r_finding < 0.6 THEN 'Upper lobe cavitation, suggestive of tuberculosis.'
            WHEN o.test_code = '36643-5' THEN 'No acute cardiopulmonary abnormality.'
            WHEN o.test_code = '11525-3' THEN 'Single live intrauterine pregnancy, cephalic presentation.'
            ELSE 'No acute intracranial abnormality.' END,
       o.confidentiality, o.sensitivity
FROM o;

-- About a third of reports have a copy kept as evidence; scanned copies wait for OCR.
WITH r AS MATERIALIZED (
  SELECT r.report_no, r.issued_at, o.facility_code, random() AS r_keep, random() AS r_type, random() AS r_size
  FROM lis.reports r JOIN lis.orders o USING (order_no)
)
INSERT INTO lis.documents (document_no, report_no, doc_type, content_type, storage_uri, sha256, size_bytes, ocr_status, created_at)
SELECT 'DOC-' || substr(report_no, 5), report_no,
       CASE WHEN r_type < 0.6 THEN 'scanned_report' ELSE 'electronic_report' END,
       CASE WHEN r_type < 0.6 THEN 'image/tiff' ELSE 'application/pdf' END,
       's3://hdw-documents/' || facility_code || '/' || to_char(issued_at, 'YYYY/MM') || '/' || report_no ||
         CASE WHEN r_type < 0.6 THEN '.tiff' ELSE '.pdf' END,
       encode(sha256(convert_to(report_no, 'UTF8')), 'hex'),
       80000 + floor(r_size * 1900000)::bigint,
       CASE WHEN r_type < 0.6 THEN 'pending' ELSE 'not_needed' END,
       issued_at + interval '10 minutes'
FROM r WHERE r_keep < 0.33;

-- EHR: procedures and the operating theatre --------------------------------------------------------------
CREATE TABLE IF NOT EXISTS ehr.procedures (
  procedure_no    text PRIMARY KEY,
  admission_no    text NOT NULL REFERENCES ehr.admissions ON DELETE CASCADE,
  procedure_code  text NOT NULL,       -- local code; mapping to SNOMED CT is a later step
  procedure_name  text NOT NULL,
  procedure_type  text NOT NULL,       -- surgical | obstetric | diagnostic | therapeutic
  performed_start timestamptz NOT NULL,
  performed_end   timestamptz NOT NULL,
  surgeon         text REFERENCES ehr.providers,
  theatre         text,
  anaesthesia     text,
  outcome         text NOT NULL,       -- successful | complication
  updated_at      timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS ehr.theatre_bookings (
  booking_no          text PRIMARY KEY,
  admission_no        text NOT NULL REFERENCES ehr.admissions ON DELETE CASCADE,
  procedure_code      text NOT NULL,
  theatre             text NOT NULL,
  scheduled_start     timestamptz NOT NULL,
  scheduled_end       timestamptz NOT NULL,
  status              text NOT NULL,   -- completed | cancelled | postponed
  cancellation_reason text,
  procedure_no        text REFERENCES ehr.procedures ON DELETE SET NULL,
  updated_at          timestamptz NOT NULL DEFAULT now());
DELETE FROM ehr.theatre_bookings; DELETE FROM ehr.procedures;

WITH cand AS (
  SELECT DISTINCT ON (a.admission_no) a.admission_no, a.facility_code, a.attending_provider, a.admitted_at, a.discharged_at,
         a.admit_type, d.icd10
  FROM ehr.admissions a JOIN ehr.admission_diagnoses d USING (admission_no)
  WHERE a.status = 'finished' AND a.discharged_at IS NOT NULL
  ORDER BY a.admission_no, d.rank
), drawn AS MATERIALIZED (
  SELECT c.*, random() AS r_do, random() AS r_kind, random() AS r_start, random() AS r_len, random() AS r_out, random() AS r_room
  FROM cand c
), chosen AS (
  SELECT d.*,
         CASE WHEN d.icd10 LIKE 'K35%' AND d.r_do < 0.9 THEN 'PRC-APPX'
              WHEN d.icd10 LIKE 'S72%' AND d.r_do < 0.8 THEN 'PRC-HIPFIX'
              WHEN d.icd10 LIKE 'O80%' THEN CASE WHEN d.r_kind < 0.3 THEN 'PRC-CS' ELSE 'PRC-NVD' END
              WHEN (d.icd10 LIKE 'J18%' OR d.icd10 LIKE 'A15%') AND d.r_do < 0.1 THEN 'PRC-BRONCH'
              WHEN d.admit_type = 'elective' AND d.r_do < 0.35 THEN CASE WHEN d.r_kind < 0.5 THEN 'PRC-HERNIA' ELSE 'PRC-DEBRID' END
         END AS code
  FROM drawn d
), catalogue (code, name, ptype, minutes_min, minutes_span, anaesthesia, in_theatre) AS (VALUES
  ('PRC-APPX',   'Appendicectomy',                    'surgical',    45, 75,  'general', true),
  ('PRC-HIPFIX', 'Internal fixation of hip fracture', 'surgical',    90, 90,  'spinal',  true),
  ('PRC-CS',     'Caesarean section',                 'obstetric',   40, 50,  'spinal',  true),
  ('PRC-NVD',    'Normal vaginal delivery',           'obstetric',   60, 360, 'none',    false),
  ('PRC-BRONCH', 'Bronchoscopy',                      'diagnostic',  20, 40,  'sedation', false),
  ('PRC-HERNIA', 'Inguinal hernia repair',            'surgical',    45, 60,  'general', true),
  ('PRC-DEBRID', 'Wound debridement',                 'therapeutic', 20, 40,  'local',   true)
), timed AS (
  SELECT c.*, k.name, k.ptype, k.anaesthesia, k.in_theatre,
         least(c.admitted_at + make_interval(hours => 2 + floor(c.r_start * 46)::int), c.discharged_at - interval '3 hours') AS t0,
         k.minutes_min + floor(c.r_len * k.minutes_span)::int AS minutes
  FROM chosen c JOIN catalogue k ON k.code = c.code
)
INSERT INTO ehr.procedures (procedure_no, admission_no, procedure_code, procedure_name, procedure_type, performed_start,
                            performed_end, surgeon, theatre, anaesthesia, outcome)
SELECT 'PRC-' || admission_no, admission_no, code, name, ptype, greatest(t0, admitted_at), greatest(t0, admitted_at) + make_interval(mins => minutes),
       attending_provider,
       CASE WHEN in_theatre THEN facility_code || CASE WHEN ptype = 'obstetric' THEN ' obstetric theatre' ELSE ' theatre ' || (1 + floor(r_room * 2)::int) END END,
       anaesthesia, CASE WHEN r_out < 0.06 THEN 'complication' ELSE 'successful' END
FROM timed;

-- Every theatre procedure was booked; about 1 in 10 extra bookings was cancelled or postponed.
WITH done AS MATERIALIZED (
  SELECT p.*, random() AS r_delay FROM ehr.procedures p WHERE p.theatre IS NOT NULL
), lost AS MATERIALIZED (
  SELECT d.*, random() AS r_keep, random() AS r_reason, random() AS r_status FROM done d
)
INSERT INTO ehr.theatre_bookings (booking_no, admission_no, procedure_code, theatre, scheduled_start, scheduled_end, status,
                                  cancellation_reason, procedure_no)
SELECT 'BK-' || admission_no, admission_no, procedure_code, theatre,
       performed_start - make_interval(mins => floor(r_delay * 90)::int),
       performed_end - make_interval(mins => floor(r_delay * 90)::int), 'completed', NULL, procedure_no
FROM done
UNION ALL
SELECT 'BK-' || admission_no || '-X', admission_no, procedure_code, theatre,
       performed_start - interval '1 day', performed_end - interval '1 day',
       CASE WHEN r_status < 0.6 THEN 'postponed' ELSE 'cancelled' END,
       (ARRAY['Patient not fit for surgery', 'Theatre time overran', 'Emergency case took priority', 'Equipment unavailable'])[1 + floor(r_reason * 4)::int],
       NULL
FROM lost WHERE r_keep < 0.1;

-- EHR: discharge summaries, symptoms and advice ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS ehr.discharge_summaries (
  admission_no   text PRIMARY KEY REFERENCES ehr.admissions ON DELETE CASCADE,
  written_at     timestamptz NOT NULL,
  author         text REFERENCES ehr.providers,
  summary        text NOT NULL,
  advice         text NOT NULL,
  follow_up_date date,
  updated_at     timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS ehr.visit_symptoms (
  id           bigserial PRIMARY KEY,
  visit_no     text NOT NULL REFERENCES ehr.visits ON DELETE CASCADE,
  symptom_code text NOT NULL,          -- ICD-10 chapter R
  recorded_at  timestamptz NOT NULL);
ALTER TABLE ehr.visits ADD COLUMN IF NOT EXISTS advice text,
                       ADD COLUMN IF NOT EXISTS follow_up_days int;
DELETE FROM ehr.discharge_summaries; DELETE FROM ehr.visit_symptoms;

WITH names (prefix, display, advice) AS (VALUES
  ('J18', 'pneumonia', 'Complete the antibiotic course. Return if breathing gets worse.'),
  ('J45', 'asthma', 'Use the reliever inhaler as needed. Avoid known triggers.'),
  ('N39', 'urinary tract infection', 'Complete the antibiotic course and drink plenty of fluids.'),
  ('E11', 'type 2 diabetes', 'Continue diabetes medicines and check blood glucose daily. Diabetes clinic in 4 weeks.'),
  ('B20', 'HIV disease', 'Continue antiretroviral therapy. Clinic review as booked.'),
  ('F32', 'depressive episode', 'Continue treatment. Follow-up with the mental health team as booked.'),
  ('A15', 'pulmonary tuberculosis', 'Take TB medicines every day for the full course. Clinic review in 2 weeks.'),
  ('I10', 'hypertension', 'Continue blood pressure medicines. Reduce salt. Review in 4 weeks.'),
  ('K35', 'acute appendicitis', 'Keep the wound clean and dry. Wound check in 1 week.'),
  ('A09', 'gastroenteritis', 'Drink oral rehydration solution. Return if unable to keep fluids down.'),
  ('B54', 'malaria', 'Complete the antimalarial course. Sleep under a treated net.'),
  ('O80', 'delivery', 'Postnatal check in 1 week. Return if there is heavy bleeding or fever.'),
  ('S72', 'fracture of the femur neck', 'Physiotherapy as taught. Fracture clinic in 2 weeks.'),
  ('I50', 'heart failure', 'Weigh yourself daily and limit fluids as advised. Review in 2 weeks.')
), adm AS MATERIALIZED (
  SELECT DISTINCT ON (a.admission_no) a.admission_no, a.attending_provider, a.admitted_at, a.discharged_at, a.disposition,
         a.admit_type, d.icd10, random() AS r_write, random() AS r_follow
  FROM ehr.admissions a JOIN ehr.admission_diagnoses d USING (admission_no)
  WHERE a.status = 'finished' AND a.discharged_at IS NOT NULL AND a.disposition <> 'deceased'
  ORDER BY a.admission_no, d.rank
)
INSERT INTO ehr.discharge_summaries (admission_no, written_at, author, summary, advice, follow_up_date)
SELECT a.admission_no, a.discharged_at - make_interval(mins => floor(a.r_write * 120)::int), a.attending_provider,
       'Admitted (' || a.admit_type || ') with ' || coalesce(n.display, 'an acute illness') || '. '
         || greatest(1, ceil(extract(epoch FROM a.discharged_at - a.admitted_at) / 86400.0))::int || '-day stay'
         || coalesce('; ' || lower(p.procedure_name) || ' performed', '') || '. '
         || CASE a.disposition WHEN 'home' THEN 'Discharged home.' WHEN 'against advice' THEN 'Left against medical advice.'
                               WHEN 'transferred' THEN 'Transferred to another hospital.' ELSE 'Discharged.' END,
       coalesce(n.advice, 'Return if symptoms come back.'),
       CASE WHEN a.r_follow < 0.85 THEN (a.discharged_at + make_interval(days => 7 + floor(a.r_follow * 21)::int))::date END
FROM adm a
LEFT JOIN names n ON a.icd10 LIKE n.prefix || '%'
LEFT JOIN ehr.procedures p ON p.admission_no = a.admission_no;

WITH symptom_map (prefix, symptom_code, chance) AS (VALUES
  ('J18', 'R50.9', 0.9), ('J18', 'R05', 0.9), ('J18', 'R06.0', 0.5), ('B54', 'R50.9', 0.95), ('B54', 'R51', 0.7),
  ('B54', 'R11', 0.3), ('A09', 'R19.7', 0.9), ('A09', 'R11', 0.6), ('N39', 'R30.0', 0.85), ('N39', 'R50.9', 0.3),
  ('E11', 'R53', 0.5), ('E11', 'R63.1', 0.4), ('I10', 'R51', 0.4), ('J45', 'R06.0', 0.9), ('J45', 'R05', 0.6),
  ('F32', 'R53', 0.6), ('A15', 'R05', 0.9), ('A15', 'R50.9', 0.6), ('A15', 'R63.4', 0.5), ('K35', 'R10.4', 0.95),
  ('K35', 'R11', 0.5), ('I50', 'R06.0', 0.8), ('I50', 'R60.0', 0.6), ('B20', 'R53', 0.4), ('B20', 'R63.4', 0.3)
), drawn AS MATERIALIZED (
  SELECT DISTINCT ON (v.visit_no, m.symptom_code) v.visit_no, coalesce(v.arrived_at, v.scheduled_at) AS at, m.symptom_code,
         m.chance, random() AS draw
  FROM ehr.visits v JOIN ehr.visit_diagnoses d USING (visit_no) JOIN symptom_map m ON d.icd10 LIKE m.prefix || '%'
  WHERE v.status IN ('arrived', 'finished')
)
INSERT INTO ehr.visit_symptoms (visit_no, symptom_code, recorded_at)
SELECT visit_no, symptom_code, at + interval '5 minutes' FROM drawn WHERE draw < chance;

WITH v AS MATERIALIZED (
  SELECT v.visit_no, (SELECT d.icd10 FROM ehr.visit_diagnoses d WHERE d.visit_no = v.visit_no ORDER BY d.rank LIMIT 1) AS icd10,
         random() AS r_follow
  FROM ehr.visits v WHERE v.status = 'finished'
)
UPDATE ehr.visits t
   SET advice = CASE WHEN v.icd10 LIKE 'E11%' THEN 'Continue medicines; diet and exercise advice given.'
                     WHEN v.icd10 LIKE 'I10%' THEN 'Continue medicines; reduce salt; check blood pressure monthly.'
                     WHEN v.icd10 LIKE 'J45%' THEN 'Inhaler technique reviewed; avoid triggers.'
                     WHEN v.icd10 LIKE 'B54%' OR v.icd10 LIKE 'J18%' OR v.icd10 LIKE 'N39%' THEN 'Complete the full course of medicines.'
                     ELSE 'Return if symptoms persist.' END,
       follow_up_days = CASE WHEN v.r_follow < 0.5 THEN (ARRAY[7, 14, 28, 90])[1 + floor(v.r_follow * 8)::int] END,
       updated_at = now()
  FROM v WHERE v.visit_no = t.visit_no;

GRANT USAGE ON SCHEMA lis TO debezium;
GRANT SELECT ON ALL TABLES IN SCHEMA ehr, billing, erp, lis TO debezium;
COMMIT;
