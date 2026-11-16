-- Synthetic demo data. Every name, ID, phone number and organisation is fictional.
-- Phones use the +000 555 prefix and emails use example.org so they can never reach a real person.
SELECT setseed(0.42);

-- EHR --------------------------------------------------------------------------------------------
INSERT INTO ehr.facilities (facility_code, name, type, region, beds) VALUES
  ('F001', 'Central General Hospital', 'hospital', 'North', 320),
  ('F002', 'Riverside District Hospital', 'hospital', 'South', 180),
  ('F003', 'Hillview Outpatient Clinic', 'clinic', 'East', 0);

INSERT INTO ehr.providers (provider_code, full_name, specialty, facility_code)
SELECT 'PR' || lpad(i::text, 3, '0'),
       'Dr ' || (ARRAY['A.','B.','C.','D.','E.','F.','G.','H.'])[1 + i % 8] || ' ' ||
       (ARRAY['Otieno','Smith','Okafor','Haddad','Nguyen','Mensah','Garcia','Kowalski','Patel','Mwangi'])[1 + i % 10],
       (ARRAY['General medicine','Surgery','Paediatrics','Obstetrics','Internal medicine','Psychiatry','Emergency medicine','Family medicine'])[1 + i % 8],
       (ARRAY['F001','F001','F002','F003'])[1 + i % 4]
FROM generate_series(1, 40) i;

INSERT INTO ehr.patients (patient_no, first_name, last_name, national_id, dob, gender, phone, email, address, town, home_facility, confidentiality, sensitivity)
SELECT 'MRN' || lpad(i::text, 6, '0'), fn, ln,
       (10000000 + floor(random() * 89999999))::bigint::text,
       date '1940-01-01' + floor(random() * (date '2024-06-30' - date '1940-01-01'))::int,
       g,
       '+000 555 ' || lpad((i % 10000)::text, 4, '0'),
       lower(fn) || '.' || lower(ln) || i || '@example.org',
       i || ' Example Road',
       (ARRAY['Northtown','Southvale','Eastport','Westfield','Lakeside'])[1 + floor(random() * 5)::int],
       (ARRAY['F001','F001','F002','F003'])[1 + floor(random() * 4)::int],
       CASE WHEN r < 0.90 THEN 'N' WHEN r < 0.98 THEN 'R' ELSE 'V' END,
       CASE WHEN s < 0.03 THEN 'HIV' WHEN s < 0.06 THEN 'PSY' WHEN s < 0.08 THEN 'ETH' ELSE '' END
FROM (
  SELECT i, random() AS r, random() AS s,
         (ARRAY['M','F'])[1 + floor(random() * 2)::int] AS g,
         (ARRAY['Amina','Brian','Chen','Daniel','Esther','Fatima','George','Hannah','Ivan','Joy','Kamau','Lina','Moses','Nadia','Omar','Priya','Quinn','Rosa','Samuel','Tendai'])[1 + floor(random() * 20)::int] AS fn,
         (ARRAY['Achieng','Baker','Chowdhury','Diallo','Evans','Fernandes','Gitau','Hassan','Ibrahim','Johnson','Kiprop','Lopez','Mutua','Novak','Owino','Perez','Rahman','Silva','Wanjiru','Zhang'])[1 + floor(random() * 20)::int] AS ln
  FROM generate_series(1, 2000) i) x;

WITH prov AS (SELECT facility_code, array_agg(provider_code) AS arr FROM ehr.providers GROUP BY facility_code),
base AS (
  SELECT i,
         'MRN' || lpad((1 + floor(random() * 2000))::int::text, 6, '0') AS patient_no,
         CASE WHEN random() < 0.65 THEN 'F001' ELSE 'F002' END AS fac,
         timestamptz '2024-01-01 00:00+00' + random() * (timestamptz '2026-11-01 00:00+00' - timestamptz '2024-01-01 00:00+00') AS adm,
         1 + floor(-ln(1 - random()) * 4)::int AS los_days
  FROM generate_series(1, 1500) i),
dated AS (
  SELECT b.*, CASE WHEN b.adm + make_interval(days => b.los_days) < now()
                   THEN b.adm + make_interval(days => b.los_days, hours => floor(random() * 12)::int) END AS dis
  FROM base b)
INSERT INTO ehr.admissions (admission_no, patient_no, facility_code, attending_provider, ward, admit_type, admitted_at, discharged_at,
                            disposition, status, confidentiality, sensitivity, clinical_note)
SELECT 'ADM' || lpad(d.i::text, 6, '0'), d.patient_no, d.fac,
       pr.arr[1 + floor(random() * cardinality(pr.arr))::int],
       (ARRAY['Medical','Surgical','Maternity','Paediatric','ICU'])[1 + floor(random() * 5)::int],
       (ARRAY['emergency','elective','maternity','transfer'])[1 + floor(random() * 4)::int],
       d.adm, d.dis,
       CASE WHEN d.dis IS NOT NULL THEN (ARRAY['home','home','home','home','transferred','deceased','against advice'])[1 + floor(random() * 7)::int] END,
       CASE WHEN d.dis IS NULL THEN 'in-progress' ELSE 'finished' END,
       p.confidentiality, p.sensitivity,
       'Admitted to ward. Free-text clinical summary for admission ' || d.i || '.'
FROM dated d JOIN ehr.patients p USING (patient_no) JOIN prov pr ON pr.facility_code = d.fac;

-- A few readmissions within 30 days, so readmission rates are not zero.
INSERT INTO ehr.admissions (admission_no, patient_no, facility_code, attending_provider, ward, admit_type, admitted_at, discharged_at,
                            disposition, status, confidentiality, sensitivity, clinical_note)
SELECT 'ADM' || lpad((100000 + row_number() OVER ())::text, 6, '0'), a.patient_no, a.facility_code, a.attending_provider, a.ward, 'emergency',
       a.discharged_at + interval '9 days', a.discharged_at + interval '13 days', 'home', 'finished',
       a.confidentiality, a.sensitivity, 'Readmission. Free-text clinical summary.'
FROM ehr.admissions a
WHERE a.status = 'finished' AND a.discharged_at < now() - interval '20 days' AND random() < 0.08;

INSERT INTO ehr.admission_diagnoses (admission_no, icd10, rank, recorded_at)
SELECT a.admission_no,
       (ARRAY['A09','B54','E11.9','I10','J18.9','O80','N39.0','K35.8','S72.0','I50.9','J45.9','A15.0','F32.9','B20'])[1 + floor(random() * 14)::int],
       g, a.admitted_at + interval '2 hours'
FROM ehr.admissions a
CROSS JOIN LATERAL generate_series(1, 1 + abs(hashtext(a.admission_no)) % 3) g;

INSERT INTO ehr.observations (admission_no, loinc, value, unit, observed_at)
SELECT a.admission_no, o.loinc, round((o.base + (random() - 0.5) * o.spread)::numeric, 1), o.unit, a.admitted_at + interval '1 hour'
FROM ehr.admissions a
CROSS JOIN (VALUES ('8867-4', 82.0, 30.0, '/min'), ('8310-5', 37.2, 2.5, 'Cel'),
                   ('8480-6', 125.0, 40.0, 'mm[Hg]'), ('59408-5', 96.0, 6.0, '%')) AS o(loinc, base, spread, unit);

WITH prov AS (SELECT facility_code, array_agg(provider_code) AS arr FROM ehr.providers GROUP BY facility_code),
base AS (
  SELECT i,
         'MRN' || lpad((1 + floor(random() * 2000))::int::text, 6, '0') AS patient_no,
         (ARRAY['F001','F002','F003','F003'])[1 + floor(random() * 4)::int] AS fac,
         timestamptz '2024-01-01 08:00+00' + make_interval(days => floor(random() * 1050)::int, hours => floor(random() * 9)::int) AS sched,
         random() AS r
  FROM generate_series(1, 6000) i)
INSERT INTO ehr.visits (visit_no, patient_no, facility_code, provider_code, department, scheduled_at, arrived_at, status,
                        confidentiality, sensitivity, clinical_note)
SELECT 'VIS' || lpad(b.i::text, 6, '0'), b.patient_no, b.fac,
       pr.arr[1 + floor(random() * cardinality(pr.arr))::int],
       (ARRAY['General OPD','Antenatal','Paediatrics','Diabetes clinic','HIV care','Mental health','Dental'])[1 + floor(random() * 7)::int],
       b.sched,
       CASE WHEN b.sched > now() OR b.r < 0.15 THEN NULL ELSE b.sched + make_interval(mins => floor(random() * 60)::int) END,
       CASE WHEN b.sched > now() THEN 'planned' WHEN b.r < 0.10 THEN 'no-show' WHEN b.r < 0.15 THEN 'cancelled' ELSE 'finished' END,
       p.confidentiality, p.sensitivity,
       'Seen in clinic. Free-text consultation note for visit ' || b.i || '.'
FROM base b JOIN ehr.patients p USING (patient_no) JOIN prov pr ON pr.facility_code = b.fac;

INSERT INTO ehr.visit_diagnoses (visit_no, icd10, rank, recorded_at)
SELECT v.visit_no,
       (ARRAY['A09','B54','E11.9','I10','J18.9','O80','N39.0','K35.8','S72.0','I50.9','J45.9','A15.0','F32.9','B20'])[1 + floor(random() * 14)::int],
       1, v.arrived_at + interval '20 minutes'
FROM ehr.visits v WHERE v.status = 'finished';

-- Consents: 5% permit sharing with the HIE for treatment, 4% refuse research, 1% refuse all sharing.
INSERT INTO ehr.consents (consent_no, patient_no, status, decision, purposes, actors, start_date, end_date)
SELECT 'CNS' || lpad((row_number() OVER (ORDER BY patient_no))::text, 6, '0'), patient_no, 'active',
       CASE WHEN r < 0.05 THEN 'permit' ELSE 'deny' END,
       CASE WHEN r < 0.05 THEN 'TREAT' WHEN r < 0.09 THEN 'HRESCH' ELSE '' END,
       CASE WHEN r < 0.05 THEN 'ORG-HIE1' ELSE '' END,
       date '2024-01-01', NULL
FROM (SELECT patient_no, random() AS r FROM ehr.patients) x
WHERE r < 0.10;

-- ERP ---------------------------------------------------------------------------------------------
INSERT INTO erp.vendors (vendor_code, name, country) VALUES
  ('V001', 'Sunrise Medical Supplies', 'Demo'), ('V002', 'Lakeside Pharmaceuticals', 'Demo'),
  ('V003', 'Summit Surgical', 'Demo'),           ('V004', 'Greenleaf Diagnostics', 'Demo'),
  ('V005', 'Harbor Lab Supplies', 'Demo'),        ('V006', 'Pioneer Pharma Distributors', 'Demo'),
  ('V007', 'Meridian Equipment', 'Demo'),         ('V008', 'Crestline Consumables', 'Demo');

INSERT INTO erp.items (item_code, name, category, atc, unit, price) VALUES
  ('D001', 'Paracetamol 500 mg tablets', 'drug', 'N02BE01', 'pack', 2.50),
  ('D002', 'Amoxicillin 500 mg capsules', 'drug', 'J01CA04', 'pack', 6.00),
  ('D003', 'Artemether/lumefantrine 20/120 mg', 'drug', 'P01BF01', 'pack', 8.50),
  ('D004', 'Metformin 500 mg tablets', 'drug', 'A10BA02', 'pack', 4.00),
  ('D005', 'Amlodipine 5 mg tablets', 'drug', 'C08CA01', 'pack', 3.50),
  ('D006', 'Ceftriaxone 1 g injection', 'drug', 'J01DD04', 'vial', 5.00),
  ('D007', 'Oral rehydration salts', 'drug', 'A07CA', 'sachet', 0.40),
  ('D008', 'Salbutamol inhaler', 'drug', 'R03AC02', 'unit', 7.00),
  ('D009', 'Omeprazole 20 mg capsules', 'drug', 'A02BC01', 'pack', 3.00),
  ('D010', 'Insulin human 100 IU/ml', 'drug', 'A10AB01', 'vial', 18.00),
  ('S001', 'Examination gloves (box of 100)', 'supply', NULL, 'box', 9.00),
  ('S002', 'Syringe 5 ml (box of 100)', 'supply', NULL, 'box', 11.00),
  ('S003', 'IV cannula 20G', 'supply', NULL, 'unit', 0.90),
  ('S004', 'Sterile gauze swabs', 'supply', NULL, 'pack', 2.20),
  ('S005', 'Surgical face masks (box of 50)', 'supply', NULL, 'box', 6.50),
  ('S006', 'Malaria rapid diagnostic test', 'supply', NULL, 'kit', 1.20),
  ('S007', 'Blood glucose test strips', 'supply', NULL, 'pack', 12.00),
  ('S008', 'Urinary catheter', 'supply', NULL, 'unit', 2.80),
  ('C001', 'Outpatient consultation', 'service', NULL, 'visit', 25.00),
  ('C002', 'Inpatient ward day', 'service', NULL, 'day', 120.00),
  ('C003', 'Full blood count', 'service', NULL, 'test', 15.00),
  ('C004', 'Chest X-ray', 'service', NULL, 'study', 40.00),
  ('C005', 'Obstetric ultrasound', 'service', NULL, 'study', 55.00),
  ('C006', 'Minor theatre procedure', 'service', NULL, 'procedure', 300.00),
  ('P001', 'Maternity package', 'package', NULL, 'package', 650.00),
  ('P002', 'Corporate wellness check', 'package', NULL, 'package', 90.00),
  ('P003', 'Diabetes care package (3 months)', 'package', NULL, 'package', 180.00);

INSERT INTO erp.customers (customer_code, name, type, payer_code, region) VALUES
  ('CU001', 'Example Logistics Ltd', 'corporate', NULL, 'North'),
  ('CU002', 'Demo Manufacturing Co', 'corporate', NULL, 'South'),
  ('CU003', 'Sample Bank Staff Scheme', 'corporate', NULL, 'North'),
  ('CU004', 'Test Schools Trust', 'corporate', NULL, 'East'),
  ('CU005', 'Payer Alpha Health Cover', 'insurer', 'ORG-PAYA', 'North'),
  ('CU006', 'Payer Beta Insurance', 'insurer', 'ORG-PAYB', 'South'),
  ('CU007', 'Government Health Fund', 'government', 'ORG-GOV', 'North'),
  ('CU008', 'Walk-in pharmacy customers', 'retail', NULL, 'North'),
  ('CU009', 'Walk-in pharmacy customers', 'retail', NULL, 'South'),
  ('CU010', 'Walk-in pharmacy customers', 'retail', NULL, 'East');

WITH base AS (
  SELECT i, (ARRAY['CU001','CU002','CU003','CU004','CU005','CU006','CU007','CU008','CU008','CU009','CU009','CU010'])[1 + floor(random() * 12)::int] AS cust,
         timestamptz '2024-01-01 09:00+00' + random() * (timestamptz '2026-11-01 00:00+00' - timestamptz '2024-01-01 09:00+00') AS at,
         random() AS r
  FROM generate_series(1, 2500) i)
INSERT INTO erp.sales_orders (order_no, customer_code, ordered_at, channel, status)
SELECT 'SO' || lpad(i::text, 6, '0'), cust, at,
       CASE WHEN cust IN ('CU008','CU009','CU010') THEN 'pharmacy' WHEN r < 0.3 THEN 'online' WHEN r < 0.5 THEN 'partner' ELSE 'direct' END,
       CASE WHEN r < 0.04 THEN 'cancelled' WHEN at > now() - interval '5 days' THEN 'open' ELSE 'fulfilled' END
FROM base;

WITH it AS (SELECT array_agg(item_code) AS arr FROM erp.items WHERE category IN ('drug', 'package'))
INSERT INTO erp.sales_order_lines (order_no, line_no, item_code, qty, unit_price)
SELECT o.order_no, g, it.arr[1 + floor(random() * cardinality(it.arr))::int], 1 + floor(random() * 10), 0
FROM erp.sales_orders o CROSS JOIN it
CROSS JOIN LATERAL generate_series(1, 1 + abs(hashtext(o.order_no)) % 3) g
ON CONFLICT DO NOTHING;
UPDATE erp.sales_order_lines l SET unit_price = i.price FROM erp.items i WHERE i.item_code = l.item_code;
UPDATE erp.sales_orders o SET total = s.t FROM (SELECT order_no, sum(qty * unit_price) t FROM erp.sales_order_lines GROUP BY 1) s WHERE s.order_no = o.order_no;

WITH base AS (
  SELECT i, 'V00' || (1 + floor(random() * 8))::int AS vendor,
         (ARRAY['F001','F001','F002','F003'])[1 + floor(random() * 4)::int] AS fac,
         timestamptz '2024-01-01 09:00+00' + random() * (timestamptz '2026-11-01 00:00+00' - timestamptz '2024-01-01 09:00+00') AS at,
         random() AS r
  FROM generate_series(1, 600) i)
INSERT INTO erp.purchase_orders (po_no, vendor_code, facility_code, ordered_at, status)
SELECT 'PO' || lpad(i::text, 6, '0'), vendor, fac, at,
       CASE WHEN r < 0.03 THEN 'cancelled' WHEN at > now() - interval '10 days' THEN 'sent'
            WHEN r < 0.10 THEN 'partially_received' ELSE 'received' END
FROM base;

WITH it AS (SELECT array_agg(item_code) AS arr FROM erp.items WHERE category IN ('drug', 'supply'))
INSERT INTO erp.po_lines (po_no, line_no, item_code, qty, unit_cost)
SELECT p.po_no, g, it.arr[1 + floor(random() * cardinality(it.arr))::int], 20 + floor(random() * 200), 0
FROM erp.purchase_orders p CROSS JOIN it
CROSS JOIN LATERAL generate_series(1, 1 + abs(hashtext(p.po_no)) % 4) g
ON CONFLICT DO NOTHING;
UPDATE erp.po_lines l SET unit_cost = round(i.price * 0.7, 2) FROM erp.items i WHERE i.item_code = l.item_code;
UPDATE erp.purchase_orders p SET total = s.t FROM (SELECT po_no, sum(qty * unit_cost) t FROM erp.po_lines GROUP BY 1) s WHERE s.po_no = p.po_no;

INSERT INTO erp.goods_receipts (grn_no, po_no, received_at, complete)
SELECT 'GRN' || substr(po_no, 3), po_no, ordered_at + make_interval(days => 2 + floor(random() * 12)::int), status = 'received'
FROM erp.purchase_orders WHERE status IN ('received', 'partially_received');

INSERT INTO erp.stock_levels (facility_code, item_code, as_of, on_hand, reorder_point)
SELECT f, i.item_code, m::date, round((50 + random() * 400)::numeric, 0), 80
FROM unnest(ARRAY['F001','F002','F003']) f
CROSS JOIN erp.items i
CROSS JOIN generate_series('2024-01-01'::date, '2026-10-01'::date, interval '1 month') m
WHERE i.category IN ('drug', 'supply');

INSERT INTO erp.gl_entries (entry_no, posted_on, account_code, account_name, cost_center, debit, credit, memo)
SELECT 'GL' || to_char(m, 'YYYYMM') || '-' || cc || '-' || a.code,
       (m + interval '1 month - 1 day')::date, a.code, a.name, cc,
       CASE WHEN a.side = 'D' THEN round((a.base * w * (0.9 + random() * 0.2))::numeric, 2) ELSE 0 END,
       CASE WHEN a.side = 'C' THEN round((a.base * w * (0.9 + random() * 0.2))::numeric, 2) ELSE 0 END,
       'Monthly posting'
FROM generate_series('2024-01-01'::date, '2026-10-01'::date, interval '1 month') m
CROSS JOIN (VALUES ('F001', 1.0), ('F002', 0.55), ('F003', 0.2), ('HQ', 0.15)) AS c(cc, w)
CROSS JOIN (VALUES ('4000', 'Patient revenue', 'C', 180000), ('4100', 'Insurance revenue', 'C', 260000),
                   ('4200', 'Product sales revenue', 'C', 60000), ('5000', 'Salaries', 'D', 210000),
                   ('5100', 'Drugs and supplies', 'D', 90000), ('5200', 'Utilities', 'D', 25000),
                   ('5300', 'Maintenance', 'D', 15000)) AS a(code, name, side, base);

INSERT INTO erp.budgets (cost_center, month, account_code, amount)
SELECT cost_center, date_trunc('month', posted_on)::date, account_code, round(((debit + credit) * (0.95 + random() * 0.1))::numeric, -2)
FROM erp.gl_entries;

-- Billing -----------------------------------------------------------------------------------------
INSERT INTO billing.payers (payer_code, name, kind) VALUES
  ('ORG-PAYA', 'Payer Alpha Health Cover', 'payer'),
  ('ORG-PAYB', 'Payer Beta Insurance', 'payer'),
  ('ORG-PAYC', 'Payer Gamma Mutual', 'payer'),
  ('ORG-GOV',  'Government Health Fund', 'government'),
  ('ORG-HIE1', 'Regional Health Information Exchange', 'hie');

INSERT INTO billing.coverages (coverage_no, patient_no, payer_code, plan, member_no, start_date, end_date, status)
SELECT 'COV' || substr(patient_no, 4), patient_no,
       (ARRAY['ORG-PAYA','ORG-PAYB','ORG-PAYC','ORG-GOV'])[1 + floor(random() * 4)::int],
       (ARRAY['Basic','Standard','Premium'])[1 + floor(random() * 3)::int],
       'MBR' || lpad(floor(random() * 10000000)::bigint::text, 7, '0'),
       date '2023-01-01', NULL, 'active'
FROM ehr.patients WHERE random() < 0.70;

WITH enc AS (
  SELECT a.patient_no, c.coverage_no, c.payer_code, a.admission_no AS enc_ref, 'IP' AS enc_type, a.facility_code,
         a.discharged_at AS enc_at, round((500 + random() * 7500)::numeric, 2) AS billed, random() AS r
  FROM ehr.admissions a JOIN billing.coverages c USING (patient_no)
  WHERE a.status = 'finished' AND random() < 0.8
  UNION ALL
  SELECT v.patient_no, c.coverage_no, c.payer_code, v.visit_no, 'OP', v.facility_code,
         v.arrived_at, round((20 + random() * 280)::numeric, 2), random()
  FROM ehr.visits v JOIN billing.coverages c USING (patient_no)
  WHERE v.status = 'finished' AND random() < 0.3)
INSERT INTO billing.claims (claim_no, patient_no, coverage_no, payer_code, encounter_ref, encounter_type, facility_code,
                            submitted_at, status, billed, approved, denial_reason)
SELECT 'CLM' || lpad((row_number() OVER (ORDER BY enc_at, enc_ref))::text, 6, '0'),
       patient_no, coverage_no, payer_code, enc_ref, enc_type, facility_code,
       least(enc_at + make_interval(days => 1 + floor(random() * 10)::int), now()),
       CASE WHEN r < 0.55 THEN 'paid' WHEN r < 0.70 THEN 'approved' WHEN r < 0.80 THEN 'partial' WHEN r < 0.92 THEN 'denied' ELSE 'submitted' END,
       billed,
       CASE WHEN r < 0.70 THEN billed WHEN r < 0.80 THEN round(billed * 0.6, 2) WHEN r < 0.92 THEN 0 END,
       CASE WHEN r >= 0.80 AND r < 0.92 THEN
         (ARRAY['Service not covered','Missing pre-authorisation','Duplicate claim','Coding error','Member not eligible'])[1 + floor(random() * 5)::int] END
FROM enc;

WITH it AS (SELECT array_agg(item_code) AS arr FROM erp.items WHERE category IN ('service', 'drug'))
INSERT INTO billing.claim_lines (claim_no, line_no, item_code, icd10, service_date, qty, billed, approved)
SELECT c.claim_no, g, it.arr[1 + floor(random() * cardinality(it.arr))::int],
       (ARRAY['A09','B54','E11.9','I10','J18.9','O80','N39.0','K35.8','S72.0','I50.9','J45.9','A15.0'])[1 + floor(random() * 12)::int],
       c.submitted_at::date, 1,
       round(c.billed / n, 2), CASE WHEN c.approved IS NOT NULL THEN round(c.approved / n, 2) END
FROM billing.claims c CROSS JOIN it
CROSS JOIN LATERAL (SELECT 1 + abs(hashtext(c.claim_no)) % 3 AS n) k
CROSS JOIN LATERAL generate_series(1, k.n) g;
UPDATE billing.claims c SET billed = s.b, approved = s.a
FROM (SELECT claim_no, sum(billed) b, sum(approved) a FROM billing.claim_lines GROUP BY 1) s WHERE s.claim_no = c.claim_no;

INSERT INTO billing.remittances (remit_no, claim_no, payer_code, paid_at, amount)
SELECT 'REM' || substr(claim_no, 4), claim_no, payer_code, submitted_at + make_interval(days => 15 + floor(random() * 45)::int), approved
FROM billing.claims
WHERE status IN ('paid', 'partial') AND submitted_at + interval '60 days' < now();

-- Invoices: one per claim, one per self-pay encounter, one per fulfilled sales order.
INSERT INTO billing.invoices (invoice_no, patient_no, customer_code, encounter_ref, encounter_type, claim_no, facility_code, issued_at, due_at, total, currency, status)
SELECT 'INV-C' || substr(c.claim_no, 4), c.patient_no, NULL, c.encounter_ref, c.encounter_type, c.claim_no, c.facility_code,
       c.submitted_at, c.submitted_at + interval '30 days', c.billed, 'USD',
       CASE WHEN r.remit_no IS NULL THEN 'issued' WHEN c.status = 'partial' THEN 'partially_paid' ELSE 'paid' END
FROM billing.claims c LEFT JOIN billing.remittances r ON r.claim_no = c.claim_no;

INSERT INTO billing.invoices (invoice_no, patient_no, customer_code, encounter_ref, encounter_type, claim_no, facility_code, issued_at, due_at, total, currency, status)
SELECT 'INV-S-' || e.ref, e.patient_no, NULL, e.ref, e.typ, NULL, e.facility_code, e.at, e.at + interval '14 days',
       e.amount, 'USD', CASE WHEN random() < 0.85 THEN 'paid' ELSE 'issued' END
FROM (
  SELECT a.admission_no AS ref, 'IP' AS typ, a.patient_no, a.facility_code, a.discharged_at AS at, round((300 + random() * 3000)::numeric, 2) AS amount
  FROM ehr.admissions a WHERE a.status = 'finished'
    AND NOT EXISTS (SELECT 1 FROM billing.coverages c WHERE c.patient_no = a.patient_no)
  UNION ALL
  SELECT v.visit_no, 'OP', v.patient_no, v.facility_code, v.arrived_at, round((15 + random() * 120)::numeric, 2)
  FROM ehr.visits v WHERE v.status = 'finished'
    AND NOT EXISTS (SELECT 1 FROM billing.coverages c WHERE c.patient_no = v.patient_no)) e;

INSERT INTO billing.invoices (invoice_no, patient_no, customer_code, encounter_ref, encounter_type, claim_no, facility_code, issued_at, due_at, total, currency, status)
SELECT 'INV-' || o.order_no, NULL, o.customer_code, NULL, NULL, NULL,
       CASE c.region WHEN 'North' THEN 'F001' WHEN 'South' THEN 'F002' ELSE 'F003' END,
       o.ordered_at, o.ordered_at + interval '30 days', o.total, 'USD',
       CASE WHEN random() < 0.8 THEN 'paid' ELSE 'issued' END
FROM erp.sales_orders o JOIN erp.customers c USING (customer_code)
WHERE o.status = 'fulfilled';

INSERT INTO billing.payments (payment_no, invoice_no, remit_no, paid_at, amount, method)
SELECT 'PAY-' || i.invoice_no, i.invoice_no, r.remit_no, r.paid_at, r.amount, 'insurer'
FROM billing.invoices i JOIN billing.remittances r ON r.claim_no = i.claim_no;

INSERT INTO billing.payments (payment_no, invoice_no, remit_no, paid_at, amount, method)
SELECT 'PAY-' || i.invoice_no, i.invoice_no, NULL, i.issued_at + make_interval(days => floor(random() * 4)::int), i.total,
       CASE WHEN i.customer_code IS NOT NULL THEN 'bank_transfer'
            ELSE (ARRAY['cash','mobile_money','mobile_money','card'])[1 + floor(random() * 4)::int] END
FROM billing.invoices i
WHERE i.status = 'paid' AND i.claim_no IS NULL;
