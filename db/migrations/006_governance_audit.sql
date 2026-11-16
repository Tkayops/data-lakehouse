-- 006 Governance (catalogue, consent) and audit (AuditEvent, Provenance, pipeline runs, data quality).
SET ROLE hdw_owner;

-- Datasets the API may expose. Anything not listed here cannot be queried through /api/v1.
CREATE TABLE governance.dataset (
  dataset            text PRIMARY KEY,          -- 'schema.table'
  domain             text NOT NULL,             -- schema of the data, or 'mart'
  kind               text NOT NULL CHECK (kind IN ('dataset', 'aggregate')),
  source_domains     text[] NOT NULL DEFAULT '{}', -- for aggregates: domains the figures come from
  description        text,
  key_columns        text[] NOT NULL DEFAULT '{}', -- primary key, used for keyset paging
  time_column        text,
  filterable_columns text[] NOT NULL DEFAULT '{}',
  published          boolean NOT NULL DEFAULT true,
  max_page_size      integer NOT NULL DEFAULT 500 CHECK (max_page_size BETWEEN 1 AND 5000)
);

CREATE TABLE governance.dataset_column (
  dataset     text NOT NULL REFERENCES governance.dataset ON DELETE CASCADE,
  column_name text NOT NULL,
  data_type   text NOT NULL,
  ordinal     integer NOT NULL,
  pii_tag     text CHECK (pii_tag IN ('name', 'national_id', 'phone', 'email', 'address', 'birth_date', 'free_text', 'patient_id')),
  PRIMARY KEY (dataset, column_name)
);

-- FHIR Consent, flattened. Empty purposes or actors mean "all".
CREATE TABLE governance.consent (
  consent_id     text PRIMARY KEY,
  patient_id     text NOT NULL REFERENCES core.patient ON DELETE CASCADE,
  status         text NOT NULL CHECK (status IN ('draft', 'active', 'inactive', 'rejected')),
  provision_type text NOT NULL CHECK (provision_type IN ('permit', 'deny')),
  purposes       text[] NOT NULL DEFAULT '{}',
  actors         text[] NOT NULL DEFAULT '{}',
  period_start   date NOT NULL,
  period_end     date,
  recorded_at    timestamptz,
  source_system  text,
  loaded_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX consent_active_patient ON governance.consent (patient_id) WHERE status = 'active';

-- FHIR AuditEvent, flattened. Written by the Kafka sink; partitioned by month for cheap retention.
CREATE TABLE audit.audit_event (
  event_id      text NOT NULL,
  recorded_at   timestamptz NOT NULL,
  action        text NOT NULL,                 -- FHIR AuditEvent.action: R read, E execute
  outcome       text NOT NULL CHECK (outcome IN ('success', 'denied', 'error')),
  subject_id    text,
  subject_roles text,                          -- JSON array as text
  org_id        text,
  purpose       text,
  client_ip     text,
  method        text,
  path          text,
  resource_kind text,
  resource_type text,
  patient_id    text,
  record_count  integer,
  access_level  text,
  alerts        text,                          -- JSON array as text
  reasons       text,                          -- JSON array as text
  request_id    text,
  PRIMARY KEY (event_id, recorded_at)
) PARTITION BY RANGE (recorded_at);
CREATE INDEX ON audit.audit_event (subject_id, recorded_at);
CREATE INDEX ON audit.audit_event (patient_id, recorded_at);

DO $$
DECLARE m date;
BEGIN
  FOR m IN SELECT generate_series('2026-01-01'::date, '2028-12-01'::date, interval '1 month')::date LOOP
    EXECUTE format('CREATE TABLE audit.%I PARTITION OF audit.audit_event FOR VALUES FROM (%L) TO (%L)',
                   'audit_event_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month')::date);
  END LOOP;
END $$;
CREATE TABLE audit.audit_event_default PARTITION OF audit.audit_event DEFAULT;

-- FHIR Provenance for each published batch.
CREATE TABLE audit.provenance (
  provenance_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  recorded_at   timestamptz NOT NULL DEFAULT now(),
  activity      text NOT NULL,                 -- e.g. 'publish'
  agent         text NOT NULL,                 -- e.g. 'dbt'
  targets       jsonb NOT NULL,                -- tables and row counts
  details       jsonb
);

CREATE TABLE audit.pipeline_run (
  run_id      text PRIMARY KEY,
  pipeline    text NOT NULL,
  started_at  timestamptz NOT NULL,
  finished_at timestamptz,
  status      text NOT NULL,
  details     jsonb
);

CREATE TABLE audit.dq_result (
  id         bigserial PRIMARY KEY,
  check_name text NOT NULL,
  checked_at timestamptz NOT NULL DEFAULT now(),
  status     text NOT NULL,
  details    jsonb
);
