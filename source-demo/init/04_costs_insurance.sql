-- Whiteboard stage 1: itemised charges, insurance benefits and pre-authorisations, facility ownership, referrals.
-- Fictional data. Runs after 02_seed.sql on a new volume. Safe to re-run on an existing demo source: it regenerates its
-- own rows (deletes stream through change-data-capture like any other change):
--   docker compose exec -T source-ehr psql -U postgres -d source -v ON_ERROR_STOP=1 -f /docker-entrypoint-initdb.d/04_costs_insurance.sql
BEGIN;

-- Identification: who owns each facility, and where patients come from and go to ----------------------
ALTER TABLE ehr.facilities ADD COLUMN IF NOT EXISTS ownership text;
UPDATE ehr.facilities
   SET ownership = CASE facility_code WHEN 'F001' THEN 'public' WHEN 'F002' THEN 'faith_based' ELSE 'private' END,
       updated_at = now();

ALTER TABLE ehr.admissions ADD COLUMN IF NOT EXISTS admit_source text,
                           ADD COLUMN IF NOT EXISTS referred_from text REFERENCES ehr.facilities,
                           ADD COLUMN IF NOT EXISTS discharged_to text REFERENCES ehr.facilities;
UPDATE ehr.admissions a
   SET admit_source = CASE a.admit_type
                        WHEN 'emergency' THEN 'emergency'
                        WHEN 'transfer' THEN 'transfer'
                        WHEN 'maternity' THEN (ARRAY['self', 'outpatient'])[1 + floor(random() * 2)::int]
                        ELSE (ARRAY['outpatient', 'referral'])[1 + floor(random() * 2)::int] END,
       referred_from = CASE WHEN a.admit_type = 'transfer' THEN CASE a.facility_code WHEN 'F001' THEN 'F002' ELSE 'F001' END END,
       discharged_to = CASE WHEN a.disposition = 'transferred' THEN CASE a.facility_code WHEN 'F001' THEN 'F002' ELSE 'F001' END END,
       updated_at = now();
-- Elective referrals mostly come from the outpatient clinic.
UPDATE ehr.admissions SET referred_from = 'F003' WHERE admit_source = 'referral' AND random() < 0.7;

ALTER TABLE ehr.visits ADD COLUMN IF NOT EXISTS referral_source text,
                       ADD COLUMN IF NOT EXISTS referred_to text REFERENCES ehr.facilities;
UPDATE ehr.visits v
   SET referral_source = (ARRAY['self', 'self', 'self', 'follow_up', 'follow_up', 'referral', 'community_health_worker'])[1 + floor(random() * 7)::int],
       referred_to = CASE WHEN v.status = 'finished' AND random() < 0.04
                          THEN (ARRAY['F001', 'F002'])[1 + floor(random() * 2)::int] END,
       updated_at = now();
UPDATE ehr.visits SET referred_to = NULL WHERE referred_to = facility_code;

-- Insurance: type of cover, yearly limit and premium ---------------------------------------------------
ALTER TABLE billing.coverages ADD COLUMN IF NOT EXISTS coverage_type text,
                              ADD COLUMN IF NOT EXISTS annual_limit numeric(14, 2),
                              ADD COLUMN IF NOT EXISTS annual_premium numeric(14, 2);
UPDATE billing.coverages
   SET coverage_type = CASE WHEN payer_code = 'ORG-GOV' THEN 'public'
                            ELSE (ARRAY['private', 'corporate'])[1 + floor(random() * 2)::int] END,
       annual_limit = CASE plan WHEN 'Basic' THEN 2000 WHEN 'Standard' THEN 5000 ELSE 15000 END,
       annual_premium = CASE WHEN payer_code = 'ORG-GOV' THEN 120
                             ELSE CASE plan WHEN 'Basic' THEN 240 WHEN 'Standard' THEN 600 ELSE 1500 END END;

-- Premiums: paid quarterly; about 1 in 12 instalments is missed.
CREATE TABLE IF NOT EXISTS billing.premium_payments (
  payment_no  text PRIMARY KEY,
  coverage_no text NOT NULL REFERENCES billing.coverages,
  period_year int NOT NULL,
  paid_on     date NOT NULL,
  amount      numeric(14, 2) NOT NULL);
DELETE FROM billing.premium_payments;
INSERT INTO billing.premium_payments (payment_no, coverage_no, period_year, paid_on, amount)
SELECT 'PRM-' || substr(c.coverage_no, 4) || '-' || y || 'Q' || q, c.coverage_no, y,
       make_date(y, 3 * q - 2, 1) + floor(random() * 20)::int, round(c.annual_premium / 4, 2)
FROM billing.coverages c
CROSS JOIN generate_series(2024, 2026) y
CROSS JOIN generate_series(1, 4) q
WHERE make_date(y, 3 * q - 2, 1) <= current_date AND random() >= 0.08;

-- Pre-authorisations: requested before insured admissions; the insurer approves, cuts or refuses them.
CREATE TABLE IF NOT EXISTS billing.preauthorizations (
  preauth_no          text PRIMARY KEY,
  coverage_no         text NOT NULL REFERENCES billing.coverages,
  patient_no          text NOT NULL,
  encounter_ref       text,
  encounter_type      text,
  facility_code       text NOT NULL,
  requested_at        timestamptz NOT NULL,
  service_category    text NOT NULL,
  service_description text NOT NULL,
  requested_amount    numeric(14, 2) NOT NULL,
  approved_amount     numeric(14, 2),
  status              text NOT NULL,
  decided_at          timestamptz,
  approver_name       text,
  updated_at          timestamptz NOT NULL DEFAULT now());
DELETE FROM billing.preauthorizations;
-- Random draws are taken per row in a materialized step: in a WHERE clause or a lateral subquery, PostgreSQL may
-- evaluate random() once per table or cache it per parameter value.
WITH adm AS MATERIALIZED (
  SELECT a.admission_no, a.patient_no, a.facility_code, a.admitted_at, a.admit_type, c.coverage_no, c.payer_code,
         random() AS r, random() AS r_lead, random() AS r_amount, random() AS r_reviewer
  FROM ehr.admissions a
  JOIN billing.coverages c ON c.patient_no = a.patient_no
  WHERE a.admit_type IN ('elective', 'maternity', 'transfer') AND a.status <> 'cancelled'
)
INSERT INTO billing.preauthorizations (preauth_no, coverage_no, patient_no, encounter_ref, encounter_type, facility_code,
                                       requested_at, service_category, service_description, requested_amount,
                                       approved_amount, status, decided_at, approver_name)
SELECT 'PA-' || admission_no, coverage_no, patient_no, admission_no, 'IP', facility_code,
       admitted_at - make_interval(hours => 2 + floor(r_lead * 70)::int),
       CASE admit_type WHEN 'maternity' THEN 'theatre' WHEN 'elective' THEN 'procedure' ELSE 'accommodation' END,
       CASE admit_type WHEN 'maternity' THEN 'Delivery and maternity stay'
                       WHEN 'elective' THEN 'Planned procedure and ward stay'
                       ELSE 'Inpatient admission and ward stay' END,
       round((400 + r_amount * 2600)::numeric, 2),
       CASE WHEN r < 0.75 THEN round((400 + r_amount * 2600)::numeric, 2)
            WHEN r < 0.87 THEN round((0.6 * (400 + r_amount * 2600))::numeric, 2)
            WHEN r < 0.95 THEN 0 END,
       CASE WHEN r < 0.75 THEN 'approved' WHEN r < 0.87 THEN 'partially_approved' WHEN r < 0.95 THEN 'denied' ELSE 'pending' END,
       CASE WHEN r < 0.95 THEN admitted_at - make_interval(hours => 1) END,
       CASE WHEN r < 0.95 THEN 'Reviewer ' || payer_code || '-' || lpad((1 + floor(r_reviewer * 12))::int::text, 2, '0') END
FROM adm;

-- Itemised charges: every patient invoice split into cost categories that add up exactly to its total.
CREATE TABLE IF NOT EXISTS billing.charges (
  charge_no    text PRIMARY KEY,
  invoice_no   text NOT NULL REFERENCES billing.invoices ON DELETE CASCADE,
  line_no      smallint NOT NULL,
  service_date date NOT NULL,
  category     text NOT NULL,
  item_code    text REFERENCES erp.items,
  description  text NOT NULL,
  qty          numeric(10, 2) NOT NULL,
  unit_price   numeric(12, 2) NOT NULL,
  amount       numeric(14, 2) NOT NULL);
DELETE FROM billing.charges;
WITH inv AS MATERIALIZED (
  SELECT i.invoice_no, i.encounter_type, i.issued_at::date AS issued_on, i.total,
         greatest(1, ceil(extract(epoch FROM a.discharged_at - a.admitted_at) / 86400.0))::int AS stay_days
  FROM billing.invoices i
  LEFT JOIN ehr.admissions a ON i.encounter_type = 'IP' AND a.admission_no = i.encounter_ref
  WHERE i.patient_no IS NOT NULL AND i.encounter_type IN ('IP', 'OP')
), catalogue (encounter_type, category, chance, weight, item_code, description) AS (VALUES
  ('OP', 'consultation',  1.00, 0.55, 'C001', 'Outpatient consultation'),
  ('OP', 'laboratory',    0.45, 0.20, 'C003', 'Laboratory tests'),
  ('OP', 'imaging',       0.12, 0.25, 'C004', 'Imaging'),
  ('OP', 'pharmacy',      0.65, 0.20, NULL,   'Medicines'),
  ('OP', 'procedure',     0.06, 0.30, NULL,   'Minor procedure'),
  ('OP', 'transport',     0.03, 0.10, NULL,   'Transport'),
  ('IP', 'accommodation', 1.00, 0.35, 'C002', 'Ward accommodation'),
  ('IP', 'attendant',     0.80, 0.08, NULL,   'Nursing and attendant care'),
  ('IP', 'meals',         0.90, 0.05, NULL,   'Meals'),
  ('IP', 'consultation',  0.90, 0.06, NULL,   'Specialist reviews'),
  ('IP', 'laboratory',    0.85, 0.10, 'C003', 'Laboratory tests'),
  ('IP', 'imaging',       0.40, 0.08, 'C004', 'Imaging'),
  ('IP', 'pharmacy',      0.95, 0.15, NULL,   'Medicines'),
  ('IP', 'procedure',     0.30, 0.10, NULL,   'Procedures'),
  ('IP', 'theatre',       0.25, 0.25, 'C006', 'Theatre and operation'),
  ('IP', 'transport',     0.05, 0.03, NULL,   'Ambulance and transport'),
  ('IP', 'other',         0.20, 0.03, NULL,   'Other charges')
), drawn AS MATERIALIZED (
  -- One draw per invoice and category (see the note on random() above).
  SELECT i.*, c.category, c.item_code, c.description, c.chance, c.weight, random() AS draw, random() AS jitter,
         random() AS r_qty, random() AS r_drug
  FROM inv i JOIN catalogue c ON c.encounter_type = i.encounter_type
), picked AS (
  SELECT d.*, weight * (0.5 + jitter) AS w FROM drawn d WHERE chance = 1 OR draw < chance
), shared AS (
  SELECT p.*, row_number() OVER (PARTITION BY invoice_no ORDER BY w DESC) AS rn,
         round((total * w / sum(w) OVER (PARTITION BY invoice_no))::numeric, 2) AS share
  FROM picked p
), lines AS (
  SELECT s.*, share + CASE WHEN rn = 1 THEN total - sum(share) OVER (PARTITION BY invoice_no) ELSE 0 END AS amount,
         CASE category WHEN 'accommodation' THEN stay_days WHEN 'meals' THEN stay_days
                       WHEN 'pharmacy' THEN 1 + floor(r_qty * 5)::int ELSE 1 END AS qty
  FROM shared s
)
INSERT INTO billing.charges (charge_no, invoice_no, line_no, service_date, category, item_code, description, qty, unit_price, amount)
SELECT invoice_no || '-' || row_number() OVER (PARTITION BY invoice_no ORDER BY rn),
       invoice_no, row_number() OVER (PARTITION BY invoice_no ORDER BY rn), issued_on, category,
       CASE WHEN category = 'pharmacy' THEN 'D00' || (1 + floor(r_drug * 9))::int ELSE item_code END,
       description, qty, round(amount / qty, 2), amount
FROM lines;

GRANT SELECT ON ALL TABLES IN SCHEMA ehr, billing, erp TO debezium;
COMMIT;
