-- 026 Scanned paper documents with OCR (pipeline/ocr). Paper that arrives as a scan or fax (referral letters, outside
-- lab reports, consent forms) is dropped into the object-storage inbox with a small metadata file naming the patient.
-- The OCR worker keeps the original unchanged (by its SHA-256), reads its text with Tesseract and lands one row here;
-- dbt publishes it, like everything else, to diagnostics.scanned_document. A page Tesseract is not sure of (mean word
-- confidence below 80) waits for a person: scripts/review-scan.sh approves it, corrects its text or rejects it.
-- The text is free text: masked like notes, never in the ML zone or the dashboards.

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hdw_ocr') THEN
    CREATE ROLE hdw_ocr NOLOGIN;   -- the OCR worker; migrate.sh sets its password from HDW_OCR_PASSWORD
  END IF;
END $$;
ALTER ROLE hdw_ocr SET pgaudit.log = 'none';
GRANT CONNECT ON DATABASE hdw TO hdw_ocr;

SET ROLE hdw_owner;

-- Landing tables (written by the OCR worker and the review script, read by dbt).
CREATE TABLE IF NOT EXISTS staging.scanned_documents (
  document_id     text PRIMARY KEY,               -- 'SCAN-' + the first 16 hex digits of the SHA-256
  sha256          text NOT NULL UNIQUE,
  patient_no      text NOT NULL,                  -- the source system's patient number, from the metadata file
  facility_id     text NOT NULL,
  document_type   text NOT NULL,
  confidentiality char(1) NOT NULL DEFAULT 'N',
  sensitivity     text,                            -- comma-separated labels, as in the source systems
  received_at     timestamptz NOT NULL,
  original_name   text NOT NULL,
  content_type    text NOT NULL,
  size_bytes      bigint NOT NULL,
  page_count      integer NOT NULL,
  storage_uri     text NOT NULL,                  -- the original, unchanged, in object storage
  ocr_text        text,
  ocr_confidence  numeric(5, 2),                  -- mean Tesseract word confidence, 0-100
  ocr_engine      text NOT NULL,
  processed_at    timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS staging.scanned_document_reviews (
  document_id    text PRIMARY KEY,
  decision       text NOT NULL CHECK (decision IN ('approved', 'corrected', 'rejected')),
  corrected_text text,
  reviewer       text NOT NULL,
  reviewed_at    timestamptz NOT NULL DEFAULT now()
);
GRANT USAGE ON SCHEMA staging TO hdw_ocr;
GRANT SELECT, INSERT, UPDATE ON staging.scanned_documents, staging.scanned_document_reviews TO hdw_ocr;

-- Published table.
CREATE TABLE IF NOT EXISTS diagnostics.scanned_document (
  document_id     text PRIMARY KEY,
  patient_id      text NOT NULL REFERENCES core.patient,
  facility_id     text NOT NULL,
  document_type   text NOT NULL CHECK (document_type IN ('lab_report', 'imaging_report', 'referral_letter',
                                                         'discharge_letter', 'consent_form', 'other')),
  received_at     timestamptz NOT NULL,
  content_type    text NOT NULL,
  size_bytes      bigint NOT NULL,
  page_count      integer NOT NULL,
  sha256          text NOT NULL,
  storage_uri     text NOT NULL,
  ocr_text        text,
  ocr_confidence  numeric(5, 2),
  review_status   text NOT NULL CHECK (review_status IN ('auto', 'needs_review', 'reviewed', 'rejected')),
  reviewed_at     timestamptz,
  confidentiality char(1) NOT NULL DEFAULT 'N',
  sensitivity     text[] NOT NULL DEFAULT '{}',
  loaded_at       timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS scanned_document_patient ON diagnostics.scanned_document (patient_id);

-- Visible when the patient is (facility or encounter, consent and the patient's labels: core.patient's own policy),
-- and the document's own labels and facility allow it.
ALTER TABLE diagnostics.scanned_document ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS api_read ON diagnostics.scanned_document;
CREATE POLICY api_read ON diagnostics.scanned_document FOR SELECT TO hdw_api USING (
  governance.ctx_ok() AND governance.label_ok(confidentiality, sensitivity) AND governance.facility_ok(facility_id)
  AND EXISTS (SELECT 1 FROM core.patient p WHERE p.patient_id = scanned_document.patient_id));

RESET ROLE;

-- PII tags: OCR text is free text.
CREATE OR REPLACE FUNCTION governance.pii_tag(schema_name text, table_name text, column_name text) RETURNS text
  LANGUAGE sql IMMUTABLE
  AS $$
    SELECT CASE
      WHEN column_name = 'patient_id' THEN 'patient_id'
      WHEN column_name IN ('note', 'denial_reason', 'service_description', 'conclusion', 'summary', 'advice', 'ocr_text') THEN 'free_text'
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
