-- 014 Whiteboard stage 1: itemised charges, insurance benefits and pre-authorisations, facility ownership, referrals.
SET ROLE hdw_owner;

-- Identification -----------------------------------------------------------------------------------------
ALTER TABLE core.facility
  ADD COLUMN ownership text CHECK (ownership IN ('public', 'private', 'faith_based', 'ngo'));

-- FHIR Encounter.hospitalization: admitSource, origin and destination.
ALTER TABLE clinical_inpatient.admission
  ADD COLUMN admit_source text CHECK (admit_source IN ('emergency', 'outpatient', 'referral', 'transfer', 'self', 'born_here')),
  ADD COLUMN referred_from_facility_id text REFERENCES core.facility,
  ADD COLUMN discharged_to_facility_id text REFERENCES core.facility;

ALTER TABLE clinical_outpatient.visit
  ADD COLUMN referral_source text CHECK (referral_source IN ('self', 'follow_up', 'referral', 'community_health_worker')),
  ADD COLUMN referred_to_facility_id text REFERENCES core.facility;

-- Insurance ----------------------------------------------------------------------------------------------
ALTER TABLE claims.coverage
  ADD COLUMN coverage_type text CHECK (coverage_type IN ('public', 'private', 'corporate')),
  ADD COLUMN annual_limit numeric(14, 2) CHECK (annual_limit >= 0),
  ADD COLUMN annual_premium numeric(14, 2) CHECK (annual_premium >= 0);

CREATE TABLE claims.premium_payment (
  payment_id  text PRIMARY KEY,
  coverage_id text NOT NULL REFERENCES claims.coverage ON DELETE CASCADE,
  period_year smallint NOT NULL,
  paid_on     date NOT NULL,
  amount      numeric(14, 2) NOT NULL CHECK (amount >= 0),
  loaded_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON claims.premium_payment (coverage_id, period_year);

-- FHIR Claim with use = preauthorization, and its ClaimResponse: what was asked for, what was approved, by whom.
CREATE TABLE claims.preauthorization (
  preauth_id          text PRIMARY KEY,
  coverage_id         text NOT NULL REFERENCES claims.coverage ON DELETE CASCADE,
  patient_id          text NOT NULL REFERENCES core.patient,
  payer_org           text NOT NULL REFERENCES core.organization,
  encounter_id        text REFERENCES core.encounter,
  facility_id         text NOT NULL REFERENCES core.facility,
  requested_at        timestamptz NOT NULL,
  service_category    text NOT NULL,
  service_description text NOT NULL,
  requested_amount    numeric(14, 2) NOT NULL CHECK (requested_amount >= 0),
  approved_amount     numeric(14, 2) CHECK (approved_amount >= 0),
  status              text NOT NULL CHECK (status IN ('pending', 'approved', 'partially_approved', 'denied')),
  decided_at          timestamptz,
  approver_name       text,
  source_recorded_at  timestamptz,
  loaded_at           timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON claims.preauthorization (coverage_id);
CREATE INDEX ON claims.preauthorization (patient_id);
CREATE INDEX ON claims.preauthorization (payer_org, requested_at);

-- One row per coverage and calendar year: premiums due and paid, benefits used and left. Computed by dbt.
CREATE TABLE claims.benefit_balance (
  coverage_id        text NOT NULL REFERENCES claims.coverage ON DELETE CASCADE,
  benefit_year       smallint NOT NULL,
  patient_id         text NOT NULL REFERENCES core.patient,
  payer_org          text NOT NULL REFERENCES core.organization,
  annual_limit       numeric(14, 2) NOT NULL,
  premium_due        numeric(14, 2) NOT NULL,
  premium_paid       numeric(14, 2) NOT NULL,
  benefits_used      numeric(14, 2) NOT NULL,
  benefits_remaining numeric(14, 2) NOT NULL,
  loaded_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (coverage_id, benefit_year)
);
CREATE INDEX ON claims.benefit_balance (patient_id);

-- Finance: FHIR ChargeItem. Every patient invoice broken down by what the money was for. --------------------
CREATE TABLE finance.charge_item (
  charge_id    text PRIMARY KEY,
  invoice_id   text NOT NULL REFERENCES finance.invoice ON DELETE CASCADE,
  line_no      smallint NOT NULL,
  patient_id   text REFERENCES core.patient,
  encounter_id text REFERENCES core.encounter,
  facility_id  text NOT NULL REFERENCES core.facility,
  service_date date NOT NULL,
  category     text NOT NULL CHECK (category IN ('consultation', 'laboratory', 'imaging', 'procedure', 'theatre', 'accommodation',
                                                 'attendant', 'meals', 'pharmacy', 'transport', 'other')),
  product_id   text REFERENCES core.product,
  description  text NOT NULL,
  quantity     numeric(10, 2) NOT NULL CHECK (quantity > 0),
  unit_price   numeric(12, 2) NOT NULL,
  amount       numeric(14, 2) NOT NULL,
  loaded_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON finance.charge_item (invoice_id);
CREATE INDEX ON finance.charge_item (encounter_id);
CREATE INDEX ON finance.charge_item (facility_id, service_date, category);

-- Row-level security: each new row is visible exactly when its parent row is (the parent's policy applies). ---
DO $$
DECLARE t record;
BEGIN
  FOR t IN
    SELECT * FROM (VALUES
      ('claims.premium_payment',   'claims.coverage', 'coverage_id'),
      ('claims.preauthorization',  'claims.coverage', 'coverage_id'),
      ('claims.benefit_balance',   'claims.coverage', 'coverage_id'),
      ('finance.charge_item',      'finance.invoice', 'invoice_id')
    ) AS v(tbl, parent, fk)
  LOOP
    EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', t.tbl);
    EXECUTE format('CREATE POLICY api_read ON %1$s FOR SELECT TO hdw_api USING (EXISTS (SELECT 1 FROM %2$s p WHERE p.%3$I = %4$s.%3$I))',
                   t.tbl, t.parent, t.fk, split_part(t.tbl, '.', 2));
  END LOOP;
END $$;

-- PII tags for masking: the insurer's reviewer is a person; the service description is free text.
CREATE OR REPLACE FUNCTION governance.pii_tag(schema_name text, table_name text, column_name text) RETURNS text
  LANGUAGE sql IMMUTABLE
  AS $$
    SELECT CASE
      WHEN column_name = 'patient_id' THEN 'patient_id'
      WHEN column_name IN ('note', 'denial_reason', 'service_description') THEN 'free_text'
      WHEN column_name = 'approver_name' THEN 'name'
      WHEN schema_name = 'core' AND table_name = 'patient' THEN
        CASE column_name
          WHEN 'given_name' THEN 'name'      WHEN 'family_name' THEN 'name'
          WHEN 'national_id' THEN 'national_id'
          WHEN 'phone' THEN 'phone'          WHEN 'email' THEN 'email'
          WHEN 'address_line' THEN 'address' WHEN 'city' THEN 'address'
          WHEN 'birth_date' THEN 'birth_date'
        END
      WHEN schema_name = 'claims' AND table_name = 'coverage' AND column_name = 'member_number' THEN 'national_id'
      WHEN schema_name = 'core' AND table_name = 'patient_identifier' AND column_name = 'source_patient_id' THEN 'national_id'
    END
  $$;

SELECT governance.refresh_catalog();
