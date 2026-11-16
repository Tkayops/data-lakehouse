-- Whiteboard stage 4: supporting operations. Assets and medical devices with their maintenance, ward beds and
-- staffing (resource management), and utilities. No patient data.
-- Fictional data (manufacturer names are made up). Runs after 06 on a new volume. Safe to re-run on an existing
-- demo source (it regenerates its own rows):
--   docker compose exec -T source-ehr psql -U postgres -d source -v ON_ERROR_STOP=1 -f /docker-entrypoint-initdb.d/07_operations.sql
-- Random draws are taken per row in MATERIALIZED steps (see 05 for why).
BEGIN;

-- Wards and their beds (EHR bed management) -------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS ehr.wards (
  facility_code text NOT NULL REFERENCES ehr.facilities,
  ward          text NOT NULL,
  ward_type     text NOT NULL,       -- critical_care | maternity | medical | paediatric | surgical
  beds          int NOT NULL,
  PRIMARY KEY (facility_code, ward));
DELETE FROM ehr.wards;
INSERT INTO ehr.wards (facility_code, ward, ward_type, beds) VALUES
  ('F001', 'ICU', 'critical_care', 20), ('F001', 'Maternity', 'maternity', 70), ('F001', 'Medical', 'medical', 100),
  ('F001', 'Paediatric', 'paediatric', 60), ('F001', 'Surgical', 'surgical', 70),
  ('F002', 'ICU', 'critical_care', 10), ('F002', 'Maternity', 'maternity', 40), ('F002', 'Medical', 'medical', 55),
  ('F002', 'Paediatric', 'paediatric', 35), ('F002', 'Surgical', 'surgical', 40);

-- Assets and medical devices (ERP fixed-asset register) ---------------------------------------------------------
CREATE TABLE IF NOT EXISTS erp.assets (
  asset_no         text PRIMARY KEY,
  facility_code    text NOT NULL,
  asset_class      text NOT NULL,     -- medical_device | building_plant | vehicle | it
  name             text NOT NULL,
  device_type      text NOT NULL,
  manufacturer     text NOT NULL,
  model            text NOT NULL,
  serial_no        text NOT NULL,
  location         text NOT NULL,
  acquired_on      date NOT NULL,
  purchase_cost    numeric(12, 2) NOT NULL,
  status           text NOT NULL,     -- in_service | under_repair | retired
  risk_class       text,              -- medical devices: I, IIa, IIb, III, or IVD
  service_months   int NOT NULL,      -- preventive maintenance interval
  next_service_due date);
CREATE TABLE IF NOT EXISTS erp.work_orders (
  work_order_no  text PRIMARY KEY,
  asset_no       text NOT NULL REFERENCES erp.assets ON DELETE CASCADE,
  kind           text NOT NULL,       -- preventive | corrective
  opened_at      timestamptz NOT NULL,
  closed_at      timestamptz,
  status         text NOT NULL,       -- closed | open
  cost           numeric(12, 2) NOT NULL,
  downtime_hours numeric(8, 1) NOT NULL);
DELETE FROM erp.work_orders; DELETE FROM erp.assets;

WITH catalogue (device_type, asset_class, risk_class, unit_cost, service_months, model) AS (VALUES
  ('Patient monitor',      'medical_device', 'IIb', 3500,  6,  'PM-700'),
  ('Infusion pump',        'medical_device', 'IIb', 1200,  6,  'IP-20'),
  ('Ventilator',           'medical_device', 'IIb', 25000, 6,  'VX-3'),
  ('Defibrillator',        'medical_device', 'IIb', 4000,  12, 'DF-5'),
  ('Oxygen concentrator',  'medical_device', 'IIa', 900,   6,  'OC-10'),
  ('Anaesthesia machine',  'medical_device', 'IIb', 30000, 6,  'AM-9'),
  ('Autoclave',            'medical_device', 'IIa', 8000,  12, 'AC-150'),
  ('X-ray unit',           'medical_device', 'IIb', 60000, 12, 'XR-1'),
  ('Ultrasound scanner',   'medical_device', 'IIa', 20000, 12, 'US-8'),
  ('Haematology analyser', 'medical_device', 'IVD', 15000, 12, 'HA-60'),
  ('Standby generator',    'building_plant', NULL,  40000, 12, 'GEN-250'),
  ('Ambulance',            'vehicle',        NULL,  45000, 6,  'AMB-4X4'),
  ('Server',               'it',             NULL,  6000,  12, 'SRV-2')
), placement (facility_code, location, device_type, qty) AS (VALUES
  ('F001', 'ICU', 'Patient monitor', 10), ('F001', 'ICU', 'Infusion pump', 6), ('F001', 'ICU', 'Ventilator', 4), ('F001', 'ICU', 'Defibrillator', 1),
  ('F001', 'Medical', 'Patient monitor', 4), ('F001', 'Medical', 'Infusion pump', 4), ('F001', 'Medical', 'Oxygen concentrator', 3), ('F001', 'Medical', 'Defibrillator', 1),
  ('F001', 'Surgical', 'Patient monitor', 4), ('F001', 'Surgical', 'Infusion pump', 4), ('F001', 'Surgical', 'Defibrillator', 1),
  ('F001', 'Paediatric', 'Patient monitor', 3), ('F001', 'Paediatric', 'Infusion pump', 3), ('F001', 'Paediatric', 'Oxygen concentrator', 2),
  ('F001', 'Maternity', 'Patient monitor', 3), ('F001', 'Maternity', 'Infusion pump', 3), ('F001', 'Maternity', 'Ultrasound scanner', 1),
  ('F001', 'Theatre', 'Anaesthesia machine', 3), ('F001', 'CSSD', 'Autoclave', 2), ('F001', 'Radiology', 'X-ray unit', 1),
  ('F001', 'Radiology', 'Ultrasound scanner', 1), ('F001', 'Laboratory', 'Haematology analyser', 1),
  ('F001', 'Plant room', 'Standby generator', 1), ('F001', 'Transport', 'Ambulance', 2), ('F001', 'Server room', 'Server', 2),
  ('F002', 'ICU', 'Patient monitor', 5), ('F002', 'ICU', 'Infusion pump', 4), ('F002', 'ICU', 'Ventilator', 2), ('F002', 'ICU', 'Defibrillator', 1),
  ('F002', 'Medical', 'Patient monitor', 3), ('F002', 'Medical', 'Infusion pump', 3), ('F002', 'Medical', 'Oxygen concentrator', 2),
  ('F002', 'Surgical', 'Patient monitor', 3), ('F002', 'Surgical', 'Infusion pump', 3), ('F002', 'Paediatric', 'Patient monitor', 2),
  ('F002', 'Paediatric', 'Oxygen concentrator', 2), ('F002', 'Maternity', 'Patient monitor', 2), ('F002', 'Maternity', 'Ultrasound scanner', 1),
  ('F002', 'Theatre', 'Anaesthesia machine', 2), ('F002', 'CSSD', 'Autoclave', 1), ('F002', 'Radiology', 'X-ray unit', 1),
  ('F002', 'Laboratory', 'Haematology analyser', 1), ('F002', 'Plant room', 'Standby generator', 1), ('F002', 'Transport', 'Ambulance', 1),
  ('F002', 'Server room', 'Server', 1),
  ('F003', 'Antenatal', 'Ultrasound scanner', 1), ('F003', 'General OPD', 'Oxygen concentrator', 1), ('F003', 'General OPD', 'Defibrillator', 1),
  ('F003', 'Plant room', 'Standby generator', 1), ('F003', 'Server room', 'Server', 1)
), units AS MATERIALIZED (
  SELECT p.facility_code, p.location, c.*, n, random() AS r_age, random() AS r_status, random() AS r_mfr, random() AS r_serial
  FROM placement p JOIN catalogue c USING (device_type) CROSS JOIN generate_series(1, p.qty) n
)
INSERT INTO erp.assets (asset_no, facility_code, asset_class, name, device_type, manufacturer, model, serial_no, location, acquired_on,
                        purchase_cost, status, risk_class, service_months, next_service_due)
SELECT 'AST-' || facility_code || '-' || upper(left(regexp_replace(location, '[^A-Za-z]', '', 'g'), 4)) || '-'
         || upper(left(regexp_replace(device_type, '[^A-Za-z]', '', 'g'), 4)) || '-' || lpad(n::text, 2, '0'),
       facility_code, asset_class, device_type || ' ' || n || ', ' || location, device_type,
       (ARRAY['Meridian Medical', 'Northline Devices', 'Vitalis Systems', 'Corvane Health'])[1 + floor(r_mfr * 4)::int],
       model, 'SN' || lpad(floor(r_serial * 1e8)::bigint::text, 8, '0'), location,
       date '2015-01-01' + floor(r_age * 3650)::int, unit_cost,
       CASE WHEN r_status < 0.05 THEN 'retired' WHEN r_status < 0.10 THEN 'under_repair' ELSE 'in_service' END,
       risk_class, service_months, NULL
FROM units;

-- Preventive maintenance at each service interval since 2024, plus repairs (corrective work orders).
WITH a AS MATERIALIZED (SELECT a.*, random() AS r_skip FROM erp.assets a WHERE a.status <> 'retired'),
due AS MATERIALIZED (
  SELECT a.asset_no, a.asset_class, a.purchase_cost, d::date AS due_on, random() AS r_do, random() AS r_late, random() AS r_cost
  FROM a CROSS JOIN generate_series(greatest(a.acquired_on, date '2024-01-01'), current_date, make_interval(months => a.service_months)) d
), repairs AS MATERIALIZED (
  SELECT a.asset_no, a.purchase_cost, n, greatest(a.acquired_on::timestamp, timestamp '2024-01-01') AS since,
         random() AS r_when, random() AS r_hours, random() AS r_cost, random() AS r_keep
  FROM a CROSS JOIN generate_series(1, 3) n
)
INSERT INTO erp.work_orders (work_order_no, asset_no, kind, opened_at, closed_at, status, cost, downtime_hours)
SELECT 'WO-P-' || asset_no || '-' || to_char(due_on, 'YYYYMM'), asset_no, 'preventive',
       due_on + make_interval(days => floor(r_late * 30)::int),
       due_on + make_interval(days => floor(r_late * 30)::int, hours => 3),
       'closed', round((purchase_cost * (0.01 + r_cost * 0.02))::numeric, 2), 3
FROM due WHERE r_do < 0.92
UNION ALL
SELECT 'WO-C-' || asset_no || '-' || n, asset_no, 'corrective',
       since + (localtimestamp - since) * r_when,
       CASE WHEN r_when < 0.98 THEN since + (localtimestamp - since) * r_when + make_interval(hours => (2 + floor(r_hours * 118))::int) END,
       CASE WHEN r_when < 0.98 THEN 'closed' ELSE 'open' END,
       round((purchase_cost * (0.02 + r_cost * 0.15))::numeric, 2), round((2 + r_hours * 118)::numeric, 1)
FROM repairs WHERE r_keep < 0.25;

-- Next service: the last preventive work order plus the interval (some are overdue).
UPDATE erp.assets t
   SET next_service_due = coalesce((SELECT max(w.opened_at)::date FROM erp.work_orders w WHERE w.asset_no = t.asset_no AND w.kind = 'preventive'),
                                   t.acquired_on) + make_interval(months => t.service_months)
 WHERE t.status <> 'retired';

-- Ward staffing: shifts planned and worked per ward, month and role (resource management) ----------------------
CREATE TABLE IF NOT EXISTS erp.ward_staffing (
  facility_code  text NOT NULL,
  ward           text NOT NULL,
  month          date NOT NULL,
  staff_role     text NOT NULL,      -- nurse | doctor | support
  planned_shifts int NOT NULL,
  worked_shifts  int NOT NULL,
  PRIMARY KEY (facility_code, ward, month, staff_role));
DELETE FROM erp.ward_staffing;
WITH grid AS MATERIALIZED (
  SELECT w.facility_code, w.ward, w.ward_type, w.beds, m::date AS month, r.staff_role, r.beds_per_staff, random() AS r_fill
  FROM ehr.wards w
  CROSS JOIN generate_series(date '2024-01-01', date '2026-10-01', interval '1 month') m
  CROSS JOIN (VALUES ('nurse', 6.0), ('doctor', 20.0), ('support', 12.0)) r(staff_role, beds_per_staff)
)
INSERT INTO erp.ward_staffing (facility_code, ward, month, staff_role, planned_shifts, worked_shifts)
SELECT facility_code, ward, month, staff_role, p, floor(p * (0.80 + r_fill * 0.20))::int
FROM (SELECT g.*, (ceil(g.beds / CASE WHEN g.ward_type = 'critical_care' THEN g.beds_per_staff / 3 ELSE g.beds_per_staff END)
                   * 2 * extract(day FROM (g.month + interval '1 month' - interval '1 day')))::int AS p
      FROM grid g) x;

-- Utilities: monthly consumption and cost per facility ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS erp.utility_readings (
  facility_code text NOT NULL,
  utility       text NOT NULL,       -- electricity | water | medical_oxygen | diesel
  month         date NOT NULL,
  quantity      numeric(14, 2) NOT NULL,
  unit          text NOT NULL,
  cost          numeric(14, 2) NOT NULL,
  PRIMARY KEY (facility_code, utility, month));
DELETE FROM erp.utility_readings;
WITH grid AS MATERIALIZED (
  SELECT f.facility_code, greatest(f.beds, 25) AS size, m::date AS month, u.utility, u.per_size, u.unit, u.price, random() AS r
  FROM ehr.facilities f
  CROSS JOIN generate_series(date '2024-01-01', date '2026-10-01', interval '1 month') m
  CROSS JOIN (VALUES ('electricity', 1400.0, 'kWh', 0.15), ('water', 15.0, 'm3', 1.20),
                     ('medical_oxygen', 9.0, 'm3', 3.00), ('diesel', 4.0, 'L', 1.10)) u(utility, per_size, unit, price)
)
INSERT INTO erp.utility_readings (facility_code, utility, month, quantity, unit, cost)
SELECT facility_code, utility, month, q, unit, round(q * price, 2)
FROM (SELECT g.*, round((g.size * g.per_size * (0.85 + g.r * 0.3)
                         * CASE WHEN g.utility = 'electricity' AND extract(month FROM g.month) IN (1, 2, 12) THEN 1.1 ELSE 1 END)::numeric, 2) AS q
      FROM grid g) x;

GRANT SELECT ON ALL TABLES IN SCHEMA ehr, billing, erp, lis TO debezium;
COMMIT;
