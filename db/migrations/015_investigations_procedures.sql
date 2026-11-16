-- 015 Whiteboard stage 2: investigations (lab and imaging), procedures and the operating theatre, discharge summaries,
-- symptoms and advice.
SET ROLE hdw_owner;

-- Diagnostics: a new domain, fed by the laboratory information system --------------------------------------
CREATE SCHEMA IF NOT EXISTS diagnostics AUTHORIZATION hdw_owner;

-- FHIR ObservationDefinition: what each test measures, in which unit, and its reference range (LOINC codes).
CREATE TABLE diagnostics.test_definition (
  test_code     text PRIMARY KEY,
  display       text NOT NULL,
  category      text NOT NULL CHECK (category IN ('laboratory', 'imaging')),
  panel_code    text REFERENCES diagnostics.test_definition,
  unit          text,
  ref_low       numeric(10, 2),
  ref_high      numeric(10, 2),
  result_kind   text NOT NULL CHECK (result_kind IN ('panel', 'numeric', 'presence', 'narrative')),
  section       text NOT NULL,
  sensitive_tag text,
  loaded_at     timestamptz NOT NULL DEFAULT now()
);

-- FHIR ServiceRequest: a test or scan ordered for a patient during a visit or admission.
CREATE TABLE diagnostics.service_request (
  order_id              text PRIMARY KEY,
  patient_id            text NOT NULL REFERENCES core.patient,
  encounter_id          text NOT NULL REFERENCES core.encounter,
  facility_id           text NOT NULL REFERENCES core.facility,
  requester_provider_id text REFERENCES core.provider,
  test_code             text NOT NULL REFERENCES diagnostics.test_definition,
  reason_icd10          text,
  ordered_at            timestamptz NOT NULL,
  priority              text NOT NULL CHECK (priority IN ('routine', 'urgent', 'stat')),
  status                text NOT NULL CHECK (status IN ('completed', 'cancelled')),
  confidentiality       char(1) NOT NULL DEFAULT 'N' CHECK (confidentiality IN ('N', 'R', 'V')),
  sensitivity           text[] NOT NULL DEFAULT '{}',
  source_recorded_at    timestamptz,
  loaded_at             timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON diagnostics.service_request (patient_id);
CREATE INDEX ON diagnostics.service_request (encounter_id);
CREATE INDEX ON diagnostics.service_request (facility_id, ordered_at);

-- FHIR DiagnosticReport: the signed-off report for an order.
CREATE TABLE diagnostics.diagnostic_report (
  report_id          text PRIMARY KEY,
  order_id           text NOT NULL UNIQUE REFERENCES diagnostics.service_request ON DELETE CASCADE,
  patient_id         text NOT NULL REFERENCES core.patient,
  encounter_id       text NOT NULL REFERENCES core.encounter,
  facility_id        text NOT NULL REFERENCES core.facility,
  report_type        text NOT NULL CHECK (report_type IN ('laboratory', 'imaging')),
  section            text NOT NULL,
  status             text NOT NULL CHECK (status IN ('final', 'amended', 'preliminary')),
  issued_at          timestamptz NOT NULL,
  conclusion         text,
  confidentiality    char(1) NOT NULL DEFAULT 'N' CHECK (confidentiality IN ('N', 'R', 'V')),
  sensitivity        text[] NOT NULL DEFAULT '{}',
  source_recorded_at timestamptz,
  loaded_at          timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON diagnostics.diagnostic_report (patient_id);
CREATE INDEX ON diagnostics.diagnostic_report (facility_id, issued_at);

-- FHIR Observation (category laboratory): one measured value, in a defined format.
CREATE TABLE diagnostics.lab_result (
  result_id      text PRIMARY KEY,
  order_id       text NOT NULL REFERENCES diagnostics.service_request ON DELETE CASCADE,
  test_code      text NOT NULL REFERENCES diagnostics.test_definition,
  value_num      numeric(12, 2),
  value_text     text,
  unit           text,
  ref_low        numeric(10, 2),
  ref_high       numeric(10, 2),
  interpretation text NOT NULL CHECK (interpretation IN ('N', 'H', 'L', 'POS', 'NEG')),
  resulted_at    timestamptz NOT NULL,
  loaded_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON diagnostics.lab_result (order_id);

-- FHIR DocumentReference: a copy of a report kept as evidence (the file itself lives in object storage).
CREATE TABLE diagnostics.document (
  document_id  text PRIMARY KEY,
  report_id    text NOT NULL REFERENCES diagnostics.diagnostic_report ON DELETE CASCADE,
  patient_id   text NOT NULL REFERENCES core.patient,
  doc_type     text NOT NULL CHECK (doc_type IN ('scanned_report', 'electronic_report')),
  content_type text NOT NULL,
  storage_uri  text NOT NULL,
  sha256       text NOT NULL,
  size_bytes   bigint NOT NULL CHECK (size_bytes > 0),
  ocr_status   text NOT NULL CHECK (ocr_status IN ('pending', 'done', 'not_needed')),
  created_at   timestamptz NOT NULL,
  loaded_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON diagnostics.document (report_id);

-- Inpatient: procedures, the operating theatre, discharge summaries ----------------------------------------
-- FHIR Procedure. Codes are local for now; mapping to SNOMED CT is a later step.
CREATE TABLE clinical_inpatient.procedure (
  procedure_id         text PRIMARY KEY,
  encounter_id         text NOT NULL REFERENCES clinical_inpatient.admission ON DELETE CASCADE,
  patient_id           text NOT NULL REFERENCES core.patient,
  facility_id          text NOT NULL REFERENCES core.facility,
  procedure_code       text NOT NULL,
  procedure_name       text NOT NULL,
  procedure_type       text NOT NULL CHECK (procedure_type IN ('surgical', 'obstetric', 'diagnostic', 'therapeutic')),
  performed_start      timestamptz NOT NULL,
  performed_end        timestamptz NOT NULL,
  surgeon_provider_id  text REFERENCES core.provider,
  theatre              text,
  anaesthesia          text,
  outcome              text NOT NULL CHECK (outcome IN ('successful', 'complication')),
  source_recorded_at   timestamptz,
  loaded_at            timestamptz NOT NULL DEFAULT now(),
  CHECK (performed_end >= performed_start)
);
CREATE INDEX ON clinical_inpatient.procedure (encounter_id);
CREATE INDEX ON clinical_inpatient.procedure (facility_id, performed_start);

-- FHIR Appointment for a theatre slot: booked, then done, cancelled or postponed.
CREATE TABLE clinical_inpatient.theatre_booking (
  booking_id          text PRIMARY KEY,
  encounter_id        text NOT NULL REFERENCES clinical_inpatient.admission ON DELETE CASCADE,
  facility_id         text NOT NULL REFERENCES core.facility,
  procedure_code      text NOT NULL,
  theatre             text NOT NULL,
  scheduled_start     timestamptz NOT NULL,
  scheduled_end       timestamptz NOT NULL,
  status              text NOT NULL CHECK (status IN ('completed', 'cancelled', 'postponed')),
  cancellation_reason text,
  procedure_id        text REFERENCES clinical_inpatient.procedure ON DELETE SET NULL,
  source_recorded_at  timestamptz,
  loaded_at           timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON clinical_inpatient.theatre_booking (facility_id, scheduled_start);

-- FHIR Composition (discharge summary): the clinical summary and advice given at discharge.
CREATE TABLE clinical_inpatient.discharge_summary (
  encounter_id       text PRIMARY KEY REFERENCES clinical_inpatient.admission ON DELETE CASCADE,
  written_at         timestamptz NOT NULL,
  author_provider_id text REFERENCES core.provider,
  summary            text NOT NULL,
  advice             text NOT NULL,
  follow_up_date     date,
  source_recorded_at timestamptz,
  loaded_at          timestamptz NOT NULL DEFAULT now()
);

-- Outpatient: symptoms and advice ---------------------------------------------------------------------------
-- FHIR Condition with category symptom, coded in ICD-10 chapter R.
CREATE TABLE clinical_outpatient.symptom (
  symptom_id   text PRIMARY KEY,
  encounter_id text NOT NULL REFERENCES clinical_outpatient.visit ON DELETE CASCADE,
  symptom_code text NOT NULL,
  recorded_at  timestamptz NOT NULL,
  loaded_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON clinical_outpatient.symptom (encounter_id);

ALTER TABLE clinical_outpatient.visit
  ADD COLUMN advice text,
  ADD COLUMN follow_up_in_days integer CHECK (follow_up_in_days > 0);

-- Grants: the API reads diagnostics through row-level security; the ML login does not. ---------------------
GRANT USAGE ON SCHEMA diagnostics TO hdw_api;
ALTER DEFAULT PRIVILEGES FOR ROLE hdw_owner IN SCHEMA diagnostics GRANT SELECT ON TABLES TO hdw_api;
GRANT SELECT ON ALL TABLES IN SCHEMA diagnostics TO hdw_api;

-- Row-level security ------------------------------------------------------------------------------------------
-- Orders and reports carry their own labels (an HIV test is labelled even when the visit is not), and are visible
-- only when their encounter is (facility, consent and the encounter's labels apply there).
ALTER TABLE diagnostics.service_request ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_read ON diagnostics.service_request FOR SELECT TO hdw_api USING (
  governance.ctx_ok() AND governance.label_ok(confidentiality, sensitivity)
  AND EXISTS (SELECT 1 FROM core.encounter e WHERE e.encounter_id = service_request.encounter_id));
ALTER TABLE diagnostics.diagnostic_report ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_read ON diagnostics.diagnostic_report FOR SELECT TO hdw_api USING (
  governance.ctx_ok() AND governance.label_ok(confidentiality, sensitivity)
  AND EXISTS (SELECT 1 FROM diagnostics.service_request s WHERE s.order_id = diagnostic_report.order_id));

-- Everything else is visible exactly when its parent row is.
DO $$
DECLARE t record;
BEGIN
  FOR t IN
    SELECT * FROM (VALUES
      ('diagnostics.lab_result',               'diagnostics.service_request',  'order_id'),
      ('diagnostics.document',                 'diagnostics.diagnostic_report', 'report_id'),
      ('clinical_inpatient.procedure',         'clinical_inpatient.admission', 'encounter_id'),
      ('clinical_inpatient.theatre_booking',   'clinical_inpatient.admission', 'encounter_id'),
      ('clinical_inpatient.discharge_summary', 'clinical_inpatient.admission', 'encounter_id'),
      ('clinical_outpatient.symptom',          'clinical_outpatient.visit',    'encounter_id')
    ) AS v(tbl, parent, fk)
  LOOP
    EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', t.tbl);
    EXECUTE format('CREATE POLICY api_read ON %1$s FOR SELECT TO hdw_api USING (EXISTS (SELECT 1 FROM %2$s p WHERE p.%3$I = %4$s.%3$I))',
                   t.tbl, t.parent, t.fk, split_part(t.tbl, '.', 2));
  END LOOP;
END $$;

-- PII tags: report conclusions, summaries and advice are free text. -------------------------------------------
CREATE OR REPLACE FUNCTION governance.pii_tag(schema_name text, table_name text, column_name text) RETURNS text
  LANGUAGE sql IMMUTABLE
  AS $$
    SELECT CASE
      WHEN column_name = 'patient_id' THEN 'patient_id'
      WHEN column_name IN ('note', 'denial_reason', 'service_description', 'conclusion', 'summary', 'advice') THEN 'free_text'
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

-- Catalogue: expose the new domains (pharmacy and operations arrive in the next stages), and say which domains
-- each mart draws on, so aggregate access is checked against the right ones.
CREATE OR REPLACE FUNCTION governance.refresh_catalog() RETURNS integer
  LANGUAGE plpgsql
  AS $$
DECLARE
  exposed constant text[] := ARRAY['core', 'clinical_inpatient', 'clinical_outpatient', 'claims', 'finance', 'sales', 'procurement',
                                   'diagnostics', 'pharmacy', 'operations', 'mart'];
  time_cols constant text[] := ARRAY['admitted_at', 'scheduled_at', 'submitted_at', 'issued_at', 'paid_at', 'ordered_at',
                                     'received_at', 'observed_at', 'recorded_at', 'posted_on', 'as_of', 'started_at', 'month',
                                     'requested_at', 'service_date', 'paid_on', 'resulted_at', 'performed_start', 'scheduled_start',
                                     'written_at', 'created_at', 'prescribed_at', 'dispensed_at', 'quarter'];
  filter_cols constant text[] := ARRAY['patient_id', 'facility_id', 'encounter_id', 'encounter_class', 'status', 'payer_org',
                                       'claim_id', 'invoice_id', 'customer_id', 'vendor_id', 'product_id', 'po_id', 'department',
                                       'ward', 'region', 'channel', 'category', 'cost_center', 'account_code', 'icd10_code',
                                       'coverage_id', 'order_id', 'report_id', 'test_code', 'report_type', 'procedure_type',
                                       'theatre', 'service_category', 'care_setting', 'symptom_code'];
  n integer;
BEGIN
  DROP TABLE IF EXISTS pg_temp.cat_rel, pg_temp.cat_col;
  CREATE TEMP TABLE cat_rel ON COMMIT DROP AS
  SELECT n.nspname AS schema_name, c.relname AS table_name, c.oid AS relid, c.relkind
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = ANY (exposed) AND c.relkind IN ('r', 'p', 'v', 'm') AND NOT c.relispartition
     AND NOT (n.nspname = 'core' AND c.relname = 'date_dim');

  CREATE TEMP TABLE cat_col ON COMMIT DROP AS
  SELECT r.schema_name, r.table_name, a.attname::text AS column_name, format_type(a.atttypid, a.atttypmod) AS data_type, a.attnum AS ordinal
    FROM cat_rel r JOIN pg_attribute a ON a.attrelid = r.relid
   WHERE a.attnum > 0 AND NOT a.attisdropped;

  INSERT INTO governance.dataset AS d (dataset, domain, kind, source_domains, key_columns, time_column, filterable_columns)
  SELECT r.schema_name || '.' || r.table_name,
         r.schema_name,
         CASE WHEN r.schema_name = 'mart' THEN 'aggregate' ELSE 'dataset' END,
         CASE WHEN r.schema_name <> 'mart' THEN '{}'::text[]
              WHEN r.table_name LIKE 'inpatient%' OR r.table_name LIKE 'theatre%' THEN ARRAY['clinical_inpatient']
              WHEN r.table_name LIKE 'outpatient%' THEN ARRAY['clinical_outpatient']
              WHEN r.table_name LIKE 'claims%' OR r.table_name LIKE 'insurance%' OR r.table_name LIKE 'preauthorization%' THEN ARRAY['claims']
              WHEN r.table_name LIKE 'finance%' OR r.table_name LIKE 'cost%' THEN ARRAY['finance']
              WHEN r.table_name LIKE 'sales%' THEN ARRAY['sales']
              WHEN r.table_name LIKE 'procurement%' THEN ARRAY['procurement']
              WHEN r.table_name LIKE 'investigations%' THEN ARRAY['diagnostics']
              WHEN r.table_name LIKE 'pharmacy%' THEN ARRAY['pharmacy']
              WHEN r.table_name LIKE 'operations%' THEN ARRAY['operations']
              ELSE ARRAY['clinical_inpatient', 'clinical_outpatient', 'claims', 'finance', 'sales', 'procurement'] END,
         coalesce(
           (SELECT array_agg(a.attname::text ORDER BY k.ord)
              FROM pg_index i
              CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, ord)
              JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
             WHERE i.indrelid = r.relid AND i.indisprimary),
           -- Views have no primary key: their grain is the non-measure columns.
           (SELECT array_agg(c.column_name ORDER BY c.ordinal) FROM cat_col c
             WHERE c.schema_name = r.schema_name AND c.table_name = r.table_name
               AND c.data_type NOT IN ('numeric', 'integer', 'bigint', 'double precision', 'real', 'smallint')
               AND c.data_type NOT LIKE 'numeric(%'),
           '{}'),
         (SELECT t.col FROM unnest(time_cols) WITH ORDINALITY AS t(col, ord)
           WHERE EXISTS (SELECT 1 FROM cat_col c WHERE c.schema_name = r.schema_name AND c.table_name = r.table_name AND c.column_name = t.col)
           ORDER BY t.ord LIMIT 1),
         coalesce((SELECT array_agg(c.column_name ORDER BY c.ordinal) FROM cat_col c
                    WHERE c.schema_name = r.schema_name AND c.table_name = r.table_name
                      AND (c.column_name = ANY (filter_cols) OR c.column_name = ANY (time_cols))), '{}')
    FROM cat_rel r
  ON CONFLICT (dataset) DO UPDATE
    SET domain = EXCLUDED.domain, kind = EXCLUDED.kind, source_domains = EXCLUDED.source_domains,
        key_columns = EXCLUDED.key_columns, time_column = EXCLUDED.time_column,
        filterable_columns = EXCLUDED.filterable_columns;

  DELETE FROM governance.dataset d
   WHERE NOT EXISTS (SELECT 1 FROM cat_rel r WHERE r.schema_name || '.' || r.table_name = d.dataset);

  DELETE FROM governance.dataset_column;
  INSERT INTO governance.dataset_column (dataset, column_name, data_type, ordinal, pii_tag)
  SELECT c.schema_name || '.' || c.table_name, c.column_name, c.data_type, c.ordinal,
         governance.pii_tag(c.schema_name, c.table_name, c.column_name)
    FROM cat_col c;

  SELECT count(*) INTO n FROM governance.dataset;
  RETURN n;
END $$;

SELECT governance.refresh_catalog();
