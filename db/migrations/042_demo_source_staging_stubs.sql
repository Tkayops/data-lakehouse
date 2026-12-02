-- 042 Empty staging stubs for the demo source systems (ehr / billing / erp / lis).
--
-- The dbt models UNION the demo source systems with SIMBIS, and read the demo tables through sources.yml. Those
-- tables (staging.ehr_*, billing_*, erp_*, lis_*) are created at runtime by the Debezium JDBC sink, so on a
-- SIMBIS-only install (no demo change capture) they do not exist and ~33 models fail with
-- 'relation "staging.ehr_..." does not exist', skipping the ~300 models that depend on them.
-- Migration 032 did this for ehr_patients and billing_coverages; this does it for the rest.
--
-- Columns and primary keys mirror the demo source schemas (source-demo/init), as the sink would create them.
-- The tables stay empty for SIMBIS-only; if the demo pipeline runs, the sink writes to them and, with
-- schema.evolution=basic, adds anything missing. Additive and idempotent (IF NOT EXISTS). Generated from the source DDL.

SET ROLE hdw_owner;

CREATE TABLE IF NOT EXISTS staging.billing_charges (
  charge_no text,
  invoice_no text,
  line_no smallint,
  service_date date,
  category text,
  item_code text,
  description text,
  qty numeric(10, 2),
  unit_price numeric(12, 2),
  amount numeric(14, 2),
  PRIMARY KEY (charge_no));
CREATE TABLE IF NOT EXISTS staging.billing_claim_lines (
  claim_no text,
  line_no smallint,
  item_code text,
  icd10 text,
  service_date date,
  qty numeric(10,2),
  billed numeric(14,2),
  approved numeric(14,2),
  PRIMARY KEY (claim_no, line_no));
CREATE TABLE IF NOT EXISTS staging.billing_claims (
  claim_no text,
  patient_no text,
  coverage_no text,
  payer_code text,
  encounter_ref text,
  encounter_type text,
  facility_code text,
  submitted_at timestamptz,
  status text,
  billed numeric(14,2),
  approved numeric(14,2),
  denial_reason text,
  updated_at timestamptz,
  PRIMARY KEY (claim_no));
CREATE TABLE IF NOT EXISTS staging.billing_invoices (
  invoice_no text,
  patient_no text,
  customer_code text,
  encounter_ref text,
  encounter_type text,
  claim_no text,
  facility_code text,
  issued_at timestamptz,
  due_at timestamptz,
  total numeric(14,2),
  currency char(3),
  status text,
  PRIMARY KEY (invoice_no));
CREATE TABLE IF NOT EXISTS staging.billing_payers (
  payer_code text,
  name text,
  kind text,
  PRIMARY KEY (payer_code));
CREATE TABLE IF NOT EXISTS staging.billing_payments (
  payment_no text,
  invoice_no text,
  remit_no text,
  paid_at timestamptz,
  amount numeric(14,2),
  method text,
  PRIMARY KEY (payment_no));
CREATE TABLE IF NOT EXISTS staging.billing_preauthorizations (
  preauth_no text,
  coverage_no text,
  patient_no text,
  encounter_ref text,
  encounter_type text,
  facility_code text,
  requested_at timestamptz,
  service_category text,
  service_description text,
  requested_amount numeric(14, 2),
  approved_amount numeric(14, 2),
  status text,
  decided_at timestamptz,
  approver_name text,
  updated_at timestamptz,
  PRIMARY KEY (preauth_no));
CREATE TABLE IF NOT EXISTS staging.billing_premium_payments (
  payment_no text,
  coverage_no text,
  period_year int,
  paid_on date,
  amount numeric(14, 2),
  PRIMARY KEY (payment_no));
CREATE TABLE IF NOT EXISTS staging.billing_remittances (
  remit_no text,
  claim_no text,
  payer_code text,
  paid_at timestamptz,
  amount numeric(14,2),
  PRIMARY KEY (remit_no));
CREATE TABLE IF NOT EXISTS staging.ehr_admission_diagnoses (
  id bigint,
  admission_no text,
  icd10 text,
  rank smallint,
  recorded_at timestamptz,
  PRIMARY KEY (id));
CREATE TABLE IF NOT EXISTS staging.ehr_admissions (
  admission_no text,
  patient_no text,
  facility_code text,
  attending_provider text,
  ward text,
  admit_type text,
  admitted_at timestamptz,
  discharged_at timestamptz,
  disposition text,
  status text,
  confidentiality char(1),
  sensitivity text,
  clinical_note text,
  updated_at timestamptz,
  admit_source text,
  referred_from text,
  discharged_to text,
  PRIMARY KEY (admission_no));
CREATE TABLE IF NOT EXISTS staging.ehr_consents (
  consent_no text,
  patient_no text,
  status text,
  decision text,
  purposes text,
  actors text,
  start_date date,
  end_date date,
  recorded_at timestamptz,
  PRIMARY KEY (consent_no));
CREATE TABLE IF NOT EXISTS staging.ehr_discharge_summaries (
  admission_no text,
  written_at timestamptz,
  author text,
  summary text,
  advice text,
  follow_up_date date,
  updated_at timestamptz,
  PRIMARY KEY (admission_no));
CREATE TABLE IF NOT EXISTS staging.ehr_facilities (
  facility_code text,
  name text,
  type text,
  region text,
  beds int,
  updated_at timestamptz,
  ownership text,
  PRIMARY KEY (facility_code));
CREATE TABLE IF NOT EXISTS staging.ehr_observations (
  id bigint,
  admission_no text,
  loinc text,
  value numeric(10,2),
  unit text,
  observed_at timestamptz,
  PRIMARY KEY (id));
CREATE TABLE IF NOT EXISTS staging.ehr_prescriptions (
  prescription_no text,
  patient_no text,
  encounter_ref text,
  encounter_type text,
  facility_code text,
  prescriber text,
  item_code text,
  dose_text text,
  qty numeric(10, 2),
  duration_days int,
  reason_icd10 text,
  prescribed_at timestamptz,
  status text,
  confidentiality char(1),
  sensitivity text,
  updated_at timestamptz,
  PRIMARY KEY (prescription_no));
CREATE TABLE IF NOT EXISTS staging.ehr_procedures (
  procedure_no text,
  admission_no text,
  procedure_code text,
  procedure_name text,
  procedure_type text,
  performed_start timestamptz,
  performed_end timestamptz,
  surgeon text,
  theatre text,
  anaesthesia text,
  outcome text,
  updated_at timestamptz,
  PRIMARY KEY (procedure_no));
CREATE TABLE IF NOT EXISTS staging.ehr_providers (
  provider_code text,
  full_name text,
  specialty text,
  facility_code text,
  updated_at timestamptz,
  PRIMARY KEY (provider_code));
CREATE TABLE IF NOT EXISTS staging.ehr_theatre_bookings (
  booking_no text,
  admission_no text,
  procedure_code text,
  theatre text,
  scheduled_start timestamptz,
  scheduled_end timestamptz,
  status text,
  cancellation_reason text,
  procedure_no text,
  updated_at timestamptz,
  PRIMARY KEY (booking_no));
CREATE TABLE IF NOT EXISTS staging.ehr_visit_diagnoses (
  id bigint,
  visit_no text,
  icd10 text,
  rank smallint,
  recorded_at timestamptz,
  PRIMARY KEY (id));
CREATE TABLE IF NOT EXISTS staging.ehr_visit_symptoms (
  id bigint,
  visit_no text,
  symptom_code text,
  recorded_at timestamptz,
  PRIMARY KEY (id));
CREATE TABLE IF NOT EXISTS staging.ehr_visits (
  visit_no text,
  patient_no text,
  facility_code text,
  provider_code text,
  department text,
  scheduled_at timestamptz,
  arrived_at timestamptz,
  status text,
  confidentiality char(1),
  sensitivity text,
  clinical_note text,
  updated_at timestamptz,
  referral_source text,
  referred_to text,
  advice text,
  follow_up_days int,
  PRIMARY KEY (visit_no));
CREATE TABLE IF NOT EXISTS staging.ehr_wards (
  facility_code text,
  ward text,
  ward_type text,
  beds int,
  PRIMARY KEY (facility_code, ward));
CREATE TABLE IF NOT EXISTS staging.erp_assets (
  asset_no text,
  facility_code text,
  asset_class text,
  name text,
  device_type text,
  manufacturer text,
  model text,
  serial_no text,
  location text,
  acquired_on date,
  purchase_cost numeric(12, 2),
  status text,
  risk_class text,
  service_months int,
  next_service_due date,
  PRIMARY KEY (asset_no));
CREATE TABLE IF NOT EXISTS staging.erp_budgets (
  cost_center text,
  month date,
  account_code text,
  amount numeric(14,2),
  PRIMARY KEY (cost_center, month, account_code));
CREATE TABLE IF NOT EXISTS staging.erp_customers (
  customer_code text,
  name text,
  type text,
  payer_code text,
  region text,
  PRIMARY KEY (customer_code));
CREATE TABLE IF NOT EXISTS staging.erp_dispenses (
  dispense_no text,
  prescription_no text,
  item_code text,
  facility_code text,
  qty numeric(10, 2),
  dispensed_at timestamptz,
  status text,
  unit_cost numeric(12, 2),
  PRIMARY KEY (dispense_no));
CREATE TABLE IF NOT EXISTS staging.erp_gl_entries (
  entry_no text,
  posted_on date,
  account_code text,
  account_name text,
  cost_center text,
  debit numeric(14,2),
  credit numeric(14,2),
  memo text,
  PRIMARY KEY (entry_no));
CREATE TABLE IF NOT EXISTS staging.erp_goods_receipts (
  grn_no text,
  po_no text,
  received_at timestamptz,
  complete boolean,
  PRIMARY KEY (grn_no));
CREATE TABLE IF NOT EXISTS staging.erp_item_ingredients (
  item_code text,
  ingredient text,
  strength_value numeric(10, 3),
  strength_unit text,
  PRIMARY KEY (item_code, ingredient));
CREATE TABLE IF NOT EXISTS staging.erp_items (
  item_code text,
  name text,
  category text,
  atc text,
  unit text,
  price numeric(12,2),
  dose_form text,
  route text,
  PRIMARY KEY (item_code));
CREATE TABLE IF NOT EXISTS staging.erp_po_lines (
  po_no text,
  line_no smallint,
  item_code text,
  qty numeric(10,2),
  unit_cost numeric(12,2),
  PRIMARY KEY (po_no, line_no));
CREATE TABLE IF NOT EXISTS staging.erp_purchase_orders (
  po_no text,
  vendor_code text,
  facility_code text,
  ordered_at timestamptz,
  status text,
  total numeric(14,2),
  PRIMARY KEY (po_no));
CREATE TABLE IF NOT EXISTS staging.erp_sales_order_lines (
  order_no text,
  line_no smallint,
  item_code text,
  qty numeric(10,2),
  unit_price numeric(12,2),
  PRIMARY KEY (order_no, line_no));
CREATE TABLE IF NOT EXISTS staging.erp_sales_orders (
  order_no text,
  customer_code text,
  ordered_at timestamptz,
  channel text,
  status text,
  total numeric(14,2),
  PRIMARY KEY (order_no));
CREATE TABLE IF NOT EXISTS staging.erp_stock_levels (
  facility_code text,
  item_code text,
  as_of date,
  on_hand numeric(12,2),
  reorder_point numeric(12,2),
  PRIMARY KEY (facility_code, item_code, as_of));
CREATE TABLE IF NOT EXISTS staging.erp_utility_readings (
  facility_code text,
  utility text,
  month date,
  quantity numeric(14, 2),
  unit text,
  cost numeric(14, 2),
  PRIMARY KEY (facility_code, utility, month));
CREATE TABLE IF NOT EXISTS staging.erp_vendors (
  vendor_code text,
  name text,
  country text,
  PRIMARY KEY (vendor_code));
CREATE TABLE IF NOT EXISTS staging.erp_ward_staffing (
  facility_code text,
  ward text,
  month date,
  staff_role text,
  planned_shifts int,
  worked_shifts int,
  PRIMARY KEY (facility_code, ward, month, staff_role));
CREATE TABLE IF NOT EXISTS staging.erp_work_orders (
  work_order_no text,
  asset_no text,
  kind text,
  opened_at timestamptz,
  closed_at timestamptz,
  status text,
  cost numeric(12, 2),
  downtime_hours numeric(8, 1),
  PRIMARY KEY (work_order_no));
CREATE TABLE IF NOT EXISTS staging.lis_documents (
  document_no text,
  report_no text,
  doc_type text,
  content_type text,
  storage_uri text,
  sha256 text,
  size_bytes bigint,
  ocr_status text,
  created_at timestamptz,
  PRIMARY KEY (document_no));
CREATE TABLE IF NOT EXISTS staging.lis_orders (
  order_no text,
  patient_no text,
  encounter_ref text,
  encounter_type text,
  facility_code text,
  ordering_provider text,
  test_code text,
  reason_icd10 text,
  ordered_at timestamptz,
  priority text,
  status text,
  confidentiality char(1),
  sensitivity text,
  updated_at timestamptz,
  PRIMARY KEY (order_no));
CREATE TABLE IF NOT EXISTS staging.lis_reports (
  report_no text,
  order_no text,
  report_type text,
  section text,
  status text,
  issued_at timestamptz,
  conclusion text,
  confidentiality char(1),
  sensitivity text,
  updated_at timestamptz,
  PRIMARY KEY (report_no));
CREATE TABLE IF NOT EXISTS staging.lis_results (
  result_no text,
  order_no text,
  test_code text,
  value_num numeric(12, 2),
  value_text text,
  unit text,
  ref_low numeric(10, 2),
  ref_high numeric(10, 2),
  flag text,
  resulted_at timestamptz,
  PRIMARY KEY (result_no));
CREATE TABLE IF NOT EXISTS staging.lis_tests (
  test_code text,
  display text,
  category text,
  panel_code text,
  unit text,
  ref_low numeric(10, 2),
  ref_high numeric(10, 2),
  result_kind text,
  section text,
  sensitive_tag text,
  PRIMARY KEY (test_code));

GRANT SELECT, INSERT, UPDATE, DELETE ON
  staging.billing_charges,
  staging.billing_claim_lines,
  staging.billing_claims,
  staging.billing_invoices,
  staging.billing_payers,
  staging.billing_payments,
  staging.billing_preauthorizations,
  staging.billing_premium_payments,
  staging.billing_remittances,
  staging.ehr_admission_diagnoses,
  staging.ehr_admissions,
  staging.ehr_consents,
  staging.ehr_discharge_summaries,
  staging.ehr_facilities,
  staging.ehr_observations,
  staging.ehr_prescriptions,
  staging.ehr_procedures,
  staging.ehr_providers,
  staging.ehr_theatre_bookings,
  staging.ehr_visit_diagnoses,
  staging.ehr_visit_symptoms,
  staging.ehr_visits,
  staging.ehr_wards,
  staging.erp_assets,
  staging.erp_budgets,
  staging.erp_customers,
  staging.erp_dispenses,
  staging.erp_gl_entries,
  staging.erp_goods_receipts,
  staging.erp_item_ingredients,
  staging.erp_items,
  staging.erp_po_lines,
  staging.erp_purchase_orders,
  staging.erp_sales_order_lines,
  staging.erp_sales_orders,
  staging.erp_stock_levels,
  staging.erp_utility_readings,
  staging.erp_vendors,
  staging.erp_ward_staffing,
  staging.erp_work_orders,
  staging.lis_documents,
  staging.lis_orders,
  staging.lis_reports,
  staging.lis_results,
  staging.lis_tests
TO hdw_loader;

RESET ROLE;
