-- 016 Whiteboard stage 3: pharmacy. Medicines and their molecules, prescriptions and dispensing.
SET ROLE hdw_owner;

CREATE SCHEMA IF NOT EXISTS pharmacy AUTHORIZATION hdw_owner;

-- FHIR Medication: dose form and route for each medicine in the product list.
CREATE TABLE pharmacy.medication (
  product_id text PRIMARY KEY REFERENCES core.product,
  dose_form  text NOT NULL,
  route      text NOT NULL,
  loaded_at  timestamptz NOT NULL DEFAULT now()
);

-- Molecule information: active ingredients (International Nonproprietary Names) and strength per unit.
CREATE TABLE pharmacy.medication_ingredient (
  product_id     text NOT NULL REFERENCES pharmacy.medication ON DELETE CASCADE,
  ingredient     text NOT NULL,
  strength_value numeric(10, 3) NOT NULL CHECK (strength_value > 0),
  strength_unit  text NOT NULL,
  loaded_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (product_id, ingredient)
);

-- FHIR MedicationRequest: a prescription written during a visit or admission.
CREATE TABLE pharmacy.medication_request (
  prescription_id        text PRIMARY KEY,
  patient_id             text NOT NULL REFERENCES core.patient,
  encounter_id           text NOT NULL REFERENCES core.encounter,
  facility_id            text NOT NULL REFERENCES core.facility,
  prescriber_provider_id text REFERENCES core.provider,
  product_id             text NOT NULL REFERENCES pharmacy.medication,
  dosage_text            text NOT NULL,
  quantity               numeric(10, 2) NOT NULL CHECK (quantity > 0),
  duration_days          integer,
  reason_icd10           text,
  prescribed_at          timestamptz NOT NULL,
  status                 text NOT NULL CHECK (status IN ('completed', 'cancelled')),
  confidentiality        char(1) NOT NULL DEFAULT 'N' CHECK (confidentiality IN ('N', 'R', 'V')),
  sensitivity            text[] NOT NULL DEFAULT '{}',
  source_recorded_at     timestamptz,
  loaded_at              timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON pharmacy.medication_request (patient_id);
CREATE INDEX ON pharmacy.medication_request (encounter_id);
CREATE INDEX ON pharmacy.medication_request (facility_id, prescribed_at);

-- FHIR MedicationDispense: what the pharmacy handed over, including prescriptions it could not fill.
CREATE TABLE pharmacy.medication_dispense (
  dispense_id     text PRIMARY KEY,
  prescription_id text NOT NULL REFERENCES pharmacy.medication_request ON DELETE CASCADE,
  product_id      text NOT NULL REFERENCES pharmacy.medication,
  facility_id     text NOT NULL REFERENCES core.facility,
  quantity        numeric(10, 2) NOT NULL CHECK (quantity >= 0),
  dispensed_at    timestamptz NOT NULL,
  status          text NOT NULL CHECK (status IN ('completed', 'partial', 'not_dispensed')),
  unit_cost       numeric(12, 2) NOT NULL,
  loaded_at       timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON pharmacy.medication_dispense (prescription_id);
CREATE INDEX ON pharmacy.medication_dispense (facility_id, dispensed_at);

GRANT USAGE ON SCHEMA pharmacy TO hdw_api;
ALTER DEFAULT PRIVILEGES FOR ROLE hdw_owner IN SCHEMA pharmacy GRANT SELECT ON TABLES TO hdw_api;
GRANT SELECT ON ALL TABLES IN SCHEMA pharmacy TO hdw_api;

-- Row-level security: prescriptions carry their own labels (antiretrovirals and antidepressants are labelled) and are
-- visible only when their encounter is; a dispense is visible when its prescription is. The medicine list and its
-- molecules hold no patient data.
ALTER TABLE pharmacy.medication_request ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_read ON pharmacy.medication_request FOR SELECT TO hdw_api USING (
  governance.ctx_ok() AND governance.label_ok(confidentiality, sensitivity)
  AND EXISTS (SELECT 1 FROM core.encounter e WHERE e.encounter_id = medication_request.encounter_id));
ALTER TABLE pharmacy.medication_dispense ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_read ON pharmacy.medication_dispense FOR SELECT TO hdw_api USING (
  EXISTS (SELECT 1 FROM pharmacy.medication_request r WHERE r.prescription_id = medication_dispense.prescription_id));

SELECT governance.refresh_catalog();
