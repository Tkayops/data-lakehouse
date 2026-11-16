-- Demo source systems: an EHR, a billing system and an ERP, each in its own schema.
-- Column names deliberately differ from the warehouse, as real source systems do.

CREATE SCHEMA ehr;
CREATE SCHEMA billing;
CREATE SCHEMA erp;

CREATE TABLE ehr.facilities (facility_code text PRIMARY KEY, name text NOT NULL, type text, region text, beds int, updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE ehr.providers (provider_code text PRIMARY KEY, full_name text NOT NULL, specialty text, facility_code text REFERENCES ehr.facilities, updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE ehr.patients (
  patient_no text PRIMARY KEY, first_name text, last_name text, national_id text, dob date, gender char(1),
  phone text, email text, address text, town text, home_facility text REFERENCES ehr.facilities,
  confidentiality char(1) NOT NULL DEFAULT 'N', sensitivity text NOT NULL DEFAULT '', updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE ehr.admissions (
  admission_no text PRIMARY KEY, patient_no text NOT NULL REFERENCES ehr.patients, facility_code text NOT NULL REFERENCES ehr.facilities,
  attending_provider text REFERENCES ehr.providers, ward text, admit_type text, admitted_at timestamptz NOT NULL, discharged_at timestamptz,
  disposition text, status text NOT NULL, confidentiality char(1) NOT NULL DEFAULT 'N', sensitivity text NOT NULL DEFAULT '',
  clinical_note text, updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE ehr.admission_diagnoses (id bigserial PRIMARY KEY, admission_no text NOT NULL REFERENCES ehr.admissions ON DELETE CASCADE, icd10 text NOT NULL, rank smallint NOT NULL, recorded_at timestamptz);
CREATE TABLE ehr.observations (id bigserial PRIMARY KEY, admission_no text NOT NULL REFERENCES ehr.admissions ON DELETE CASCADE, loinc text NOT NULL, value numeric(10,2), unit text, observed_at timestamptz NOT NULL);
CREATE TABLE ehr.visits (
  visit_no text PRIMARY KEY, patient_no text NOT NULL REFERENCES ehr.patients, facility_code text NOT NULL REFERENCES ehr.facilities,
  provider_code text REFERENCES ehr.providers, department text, scheduled_at timestamptz NOT NULL, arrived_at timestamptz, status text NOT NULL,
  confidentiality char(1) NOT NULL DEFAULT 'N', sensitivity text NOT NULL DEFAULT '', clinical_note text, updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE ehr.visit_diagnoses (id bigserial PRIMARY KEY, visit_no text NOT NULL REFERENCES ehr.visits ON DELETE CASCADE, icd10 text NOT NULL, rank smallint NOT NULL, recorded_at timestamptz);
CREATE TABLE ehr.consents (
  consent_no text PRIMARY KEY, patient_no text NOT NULL REFERENCES ehr.patients, status text NOT NULL, decision text NOT NULL,
  purposes text NOT NULL DEFAULT '', actors text NOT NULL DEFAULT '', start_date date NOT NULL, end_date date, recorded_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE billing.payers (payer_code text PRIMARY KEY, name text NOT NULL, kind text NOT NULL);
CREATE TABLE billing.coverages (coverage_no text PRIMARY KEY, patient_no text NOT NULL, payer_code text NOT NULL REFERENCES billing.payers, plan text, member_no text, start_date date NOT NULL, end_date date, status text NOT NULL);
CREATE TABLE billing.claims (
  claim_no text PRIMARY KEY, patient_no text NOT NULL, coverage_no text REFERENCES billing.coverages, payer_code text NOT NULL REFERENCES billing.payers,
  encounter_ref text, encounter_type text, facility_code text NOT NULL, submitted_at timestamptz NOT NULL, status text NOT NULL,
  billed numeric(14,2) NOT NULL, approved numeric(14,2), denial_reason text, updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE billing.claim_lines (claim_no text NOT NULL REFERENCES billing.claims ON DELETE CASCADE, line_no smallint NOT NULL, item_code text, icd10 text, service_date date, qty numeric(10,2) NOT NULL, billed numeric(14,2) NOT NULL, approved numeric(14,2), PRIMARY KEY (claim_no, line_no));
CREATE TABLE billing.remittances (remit_no text PRIMARY KEY, claim_no text NOT NULL REFERENCES billing.claims, payer_code text NOT NULL, paid_at timestamptz NOT NULL, amount numeric(14,2) NOT NULL);
CREATE TABLE billing.invoices (
  invoice_no text PRIMARY KEY, patient_no text, customer_code text, encounter_ref text, encounter_type text, claim_no text,
  facility_code text NOT NULL, issued_at timestamptz NOT NULL, due_at timestamptz, total numeric(14,2) NOT NULL, currency char(3) NOT NULL, status text NOT NULL);
CREATE TABLE billing.payments (payment_no text PRIMARY KEY, invoice_no text NOT NULL REFERENCES billing.invoices, remit_no text, paid_at timestamptz NOT NULL, amount numeric(14,2) NOT NULL, method text NOT NULL);

CREATE TABLE erp.vendors (vendor_code text PRIMARY KEY, name text NOT NULL, country text);
CREATE TABLE erp.items (item_code text PRIMARY KEY, name text NOT NULL, category text NOT NULL, atc text, unit text, price numeric(12,2));
CREATE TABLE erp.customers (customer_code text PRIMARY KEY, name text NOT NULL, type text NOT NULL, payer_code text, region text);
CREATE TABLE erp.sales_orders (order_no text PRIMARY KEY, customer_code text NOT NULL REFERENCES erp.customers, ordered_at timestamptz NOT NULL, channel text NOT NULL, status text NOT NULL, total numeric(14,2) NOT NULL DEFAULT 0);
CREATE TABLE erp.sales_order_lines (order_no text NOT NULL REFERENCES erp.sales_orders ON DELETE CASCADE, line_no smallint NOT NULL, item_code text NOT NULL REFERENCES erp.items, qty numeric(10,2) NOT NULL, unit_price numeric(12,2) NOT NULL, PRIMARY KEY (order_no, line_no));
CREATE TABLE erp.purchase_orders (po_no text PRIMARY KEY, vendor_code text NOT NULL REFERENCES erp.vendors, facility_code text NOT NULL, ordered_at timestamptz NOT NULL, status text NOT NULL, total numeric(14,2) NOT NULL DEFAULT 0);
CREATE TABLE erp.po_lines (po_no text NOT NULL REFERENCES erp.purchase_orders ON DELETE CASCADE, line_no smallint NOT NULL, item_code text NOT NULL REFERENCES erp.items, qty numeric(10,2) NOT NULL, unit_cost numeric(12,2) NOT NULL, PRIMARY KEY (po_no, line_no));
CREATE TABLE erp.goods_receipts (grn_no text PRIMARY KEY, po_no text NOT NULL REFERENCES erp.purchase_orders, received_at timestamptz NOT NULL, complete boolean NOT NULL);
CREATE TABLE erp.stock_levels (facility_code text NOT NULL, item_code text NOT NULL REFERENCES erp.items, as_of date NOT NULL, on_hand numeric(12,2) NOT NULL, reorder_point numeric(12,2), PRIMARY KEY (facility_code, item_code, as_of));
CREATE TABLE erp.gl_entries (entry_no text PRIMARY KEY, posted_on date NOT NULL, account_code text NOT NULL, account_name text, cost_center text NOT NULL, debit numeric(14,2) NOT NULL DEFAULT 0, credit numeric(14,2) NOT NULL DEFAULT 0, memo text);
CREATE TABLE erp.budgets (cost_center text NOT NULL, month date NOT NULL, account_code text NOT NULL, amount numeric(14,2) NOT NULL, PRIMARY KEY (cost_center, month, account_code));
