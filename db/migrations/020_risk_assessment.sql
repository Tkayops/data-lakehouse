-- 020 Readmission risk predictions (FHIR RiskAssessment), written by the Data API when a care team asks for one
-- (POST /fhir/Encounter/{id}/$readmission-risk) and read back as FHIR RiskAssessment. Each row keeps the model
-- version, the score, the threshold and the exact features used, for audit and drift monitoring.
-- Visible exactly when the stay is: row-level security follows the admission (facility, consent, labels).
SET ROLE hdw_owner;

CREATE SCHEMA IF NOT EXISTS serving AUTHORIZATION hdw_owner;

CREATE TABLE serving.risk_assessment (
  assessment_id  text PRIMARY KEY,
  encounter_id   text NOT NULL REFERENCES clinical_inpatient.admission ON DELETE CASCADE,
  patient_id     text NOT NULL,
  facility_id    text NOT NULL,
  model_name     text NOT NULL,
  model_version  text NOT NULL,
  model_approved boolean NOT NULL,          -- false: an unapproved candidate, allowed only in dev for testing
  score          numeric NOT NULL CHECK (score BETWEEN 0 AND 1),
  threshold      numeric NOT NULL,
  flagged        boolean NOT NULL,
  features       jsonb NOT NULL,
  requested_by   text NOT NULL,
  purpose        text NOT NULL,
  request_id     text,
  created_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX risk_assessment_encounter_idx ON serving.risk_assessment (encounter_id);
CREATE INDEX risk_assessment_patient_idx ON serving.risk_assessment (patient_id);

ALTER TABLE serving.risk_assessment ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_read ON serving.risk_assessment FOR SELECT TO hdw_api
  USING (EXISTS (SELECT 1 FROM clinical_inpatient.admission a WHERE a.encounter_id = risk_assessment.encounter_id));
-- The API decides who may ask (policy, purpose, consent) before it writes; rows are only ever added.
CREATE POLICY api_insert ON serving.risk_assessment FOR INSERT TO hdw_api WITH CHECK (true);

GRANT USAGE ON SCHEMA serving TO hdw_api;
GRANT SELECT, INSERT ON serving.risk_assessment TO hdw_api;
