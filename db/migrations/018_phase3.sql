-- 018 Phase 3: the OMOP research model and search over clinical notes.
SET ROLE hdw_owner;

-- OMOP research model ---------------------------------------------------------------------------------
-- OMOP CDM 5.4 tables, built by dbt (pipeline/dbt/models/omop) from the published tables with the same rules as
-- the ML zone: no direct identifiers, no patient who refused research, nothing restricted or labelled, no
-- sensitive codes, no free text. Read by data scientists as hdw_ml, like the ML zone.
CREATE SCHEMA IF NOT EXISTS omop AUTHORIZATION hdw_owner;
GRANT USAGE ON SCHEMA omop TO hdw_ml;
ALTER DEFAULT PRIVILEGES FOR ROLE hdw_owner IN SCHEMA omop GRANT SELECT ON TABLES TO hdw_ml;

-- Per-patient date shift for the research model: every date of one patient moves by the same number of days,
-- between -183 and +183, so intervals and ages stay true but real dates are hidden. A keyed hash of the patient,
-- domain-separated from research_id and stay_key; without the research key the shift cannot be worked out.
CREATE FUNCTION governance.date_shift_days(patient_id text) RETURNS integer
  LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path = pg_catalog, public
  AS $$
    SELECT (('x' || substr(encode(hmac('shift:' || patient_id, s.value, 'sha256'), 'hex'), 1, 7))::bit(28)::int % 367) - 183
      FROM governance.secret s WHERE s.name = 'research_key'
  $$;
REVOKE EXECUTE ON FUNCTION governance.date_shift_days(text) FROM PUBLIC;

-- Search over clinical notes ---------------------------------------------------------------------------
-- Full-text indexes on every free-text note. Publishing upserts into these tables, so the indexes stay.
CREATE INDEX discharge_summary_fts ON clinical_inpatient.discharge_summary
  USING gin (to_tsvector('english', summary || ' ' || advice));
CREATE INDEX admission_note_fts ON clinical_inpatient.admission
  USING gin (to_tsvector('english', coalesce(note, '')));
CREATE INDEX visit_note_fts ON clinical_outpatient.visit
  USING gin (to_tsvector('english', coalesce(note, '') || ' ' || coalesce(advice, '')));
CREATE INDEX diagnostic_report_fts ON diagnostics.diagnostic_report
  USING gin (to_tsvector('english', coalesce(conclusion, '')));

-- One view over all notes. security_invoker: it runs with the caller's rights, so row-level security on every
-- table underneath (facility, consent, confidentiality and sensitivity labels) applies exactly as for FHIR reads.
CREATE SCHEMA IF NOT EXISTS search AUTHORIZATION hdw_owner;
CREATE VIEW search.clinical_note WITH (security_invoker = true) AS
SELECT 'discharge-summary.' || d.encounter_id AS note_id, 'discharge_summary' AS note_type,
       'clinical_inpatient' AS domain, a.patient_id, d.encounter_id, a.facility_id, d.written_at,
       d.summary || ' ' || d.advice AS body, to_tsvector('english', d.summary || ' ' || d.advice) AS tsv
  FROM clinical_inpatient.discharge_summary d
  JOIN clinical_inpatient.admission a ON a.encounter_id = d.encounter_id
UNION ALL
SELECT 'admission-note.' || encounter_id, 'admission_note', 'clinical_inpatient', patient_id, encounter_id, facility_id,
       admitted_at, note, to_tsvector('english', coalesce(note, ''))
  FROM clinical_inpatient.admission
 WHERE note IS NOT NULL
UNION ALL
SELECT 'visit-note.' || encounter_id, 'visit_note', 'clinical_outpatient', patient_id, encounter_id, facility_id,
       coalesce(arrived_at, scheduled_at), concat_ws(' ', note, advice),
       to_tsvector('english', coalesce(note, '') || ' ' || coalesce(advice, ''))
  FROM clinical_outpatient.visit
 WHERE note IS NOT NULL OR advice IS NOT NULL
UNION ALL
SELECT 'diagnostic-report.' || report_id, 'diagnostic_report', 'diagnostics', patient_id, encounter_id, facility_id,
       issued_at, conclusion, to_tsvector('english', coalesce(conclusion, ''))
  FROM diagnostics.diagnostic_report
 WHERE conclusion IS NOT NULL;

GRANT USAGE ON SCHEMA search TO hdw_api;
GRANT SELECT ON search.clinical_note TO hdw_api;
