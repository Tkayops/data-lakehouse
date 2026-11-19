-- 038 SIMBIS slice 8–9: invoices (billing headers), coverage (from the patient master) and claims (NHIF/SHA).
-- Member numbers stay sealed (024); the payer crosswalk (034) gives the organisation. Charge-line detail deferred.
-- Additive. DRAFT.

SET ROLE hdw_owner;

-- Billing headers from the per-service bill tables (loaded with a 'source' tag).
CREATE TABLE IF NOT EXISTS staging.simbis_bill (
  bill_key text PRIMARY KEY,   -- source || ':' || billnumber
  source text NOT NULL, billnumber text NOT NULL, patientcode text, billdate timestamptz, grandtotal numeric(13,2),
  payment_mode text, location_code text,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

-- NHIF/SHA inpatient claims.
CREATE TABLE IF NOT EXISTS staging.simbis_ip_nhifprocessing (
  claim_key text PRIMARY KEY, patientcode text NOT NULL, patientvisitcode text, submitted_at timestamptz,
  nhif_claim numeric(13,2), status text, location_code text,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

GRANT SELECT, INSERT, UPDATE ON staging.simbis_bill, staging.simbis_ip_nhifprocessing TO hdw_loader;

CREATE OR REPLACE VIEW staging.simbis_invoices AS
SELECT 'simbis:inv:' || bill_key AS invoice_id, patientcode, null::text AS customer_id, null::text AS encounter_id,
       null::text AS claim_id,
       case when nullif(trim(location_code),'') is not null then 'SMB-'||location_code end AS facility_id,
       billdate AS issued_at, null::timestamptz AS due_at, grandtotal AS total, 'KES'::char(3) AS currency,
       'issued'::text AS status
FROM staging.simbis_bill;

-- Coverage comes from the patient master (payer + member number), linked straight to the patient.
CREATE OR REPLACE VIEW staging.simbis_coverages AS
SELECT 'simbis:cov:' || s.customercode AS coverage_id, s.customercode AS patientcode,
       o.org_id AS payer_org, nullif(trim(s.payer),'') AS plan_name,
       s.member_no AS member_no,   -- sealed; dbt applies sealed_to_protected
       null::date AS start_date, null::date AS end_date, 'active'::text AS status,
       o.org_type AS coverage_type, null::numeric AS annual_limit, null::numeric AS annual_premium
FROM staging.simbis_master_customer s, LATERAL governance.simbis_payer(s.payer) o
WHERE s.member_no IS NOT NULL AND o.org_id IS NOT NULL;

CREATE OR REPLACE VIEW staging.simbis_claims AS
SELECT 'simbis:clm:' || c.claim_key AS claim_id, c.patientcode, null::text AS coverage_id, 'SMB-SHA'::text AS payer_org,
       'simbis:ip:' || c.patientvisitcode AS encounter_id,
       case when nullif(trim(c.location_code),'') is not null then 'SMB-'||c.location_code end AS facility_id,
       c.submitted_at, nullif(trim(c.status),'') AS status, c.nhif_claim AS total_billed, null::numeric AS total_approved,
       null::text AS denial_reason, c.updated_at AS source_recorded_at
FROM staging.simbis_ip_nhifprocessing c;

GRANT SELECT ON staging.simbis_invoices, staging.simbis_coverages, staging.simbis_claims TO hdw_loader, hdw_owner;
RESET ROLE;

-- Deferred: charge-item line detail (finance.charge_item); invoice<->encounter link; private-insurer claims;
-- claim lines, preauthorizations (savannah_authid), remittances.
