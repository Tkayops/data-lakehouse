-- 040 Access grants and patient data validation.
--
-- Two additions the Data API uses (api/app/access.py, api/app/validation.py):
--
--  1. access.access_grant: people and organisations are granted access to named API endpoints at a named privilege
--     level, for stated purposes, until a date. The API reads the active grants for the caller on every request and
--     gives them to the policy engine (OPA) as extra, grant-shaped roles, so a grant is decided by the same rules as
--     any role: nothing here bypasses OPA, and a revoked or expired grant stops working at once.
--
--  2. validation.*: a manual validation layer for patient data. It compares one person's record across the layers
--     (the landed source rows in staging, the curated core.patient, and, in the API, the FHIR output), lists the
--     people whose layers disagree, and keeps a person-by-person log of what a data steward decided.
--
-- Additive: new schemas, tables and functions only. Nothing existing is changed. The comparison reads the staging
-- tables the demo EHR and SIMBIS land in, so it runs as the owner (SECURITY DEFINER) behind functions that only the
-- API's login may execute; the API checks the caller is a data steward and audits every use.

SET ROLE hdw_owner;

-- ---------------------------------------------------------------------------------------------------------------
-- 1. Access grants
-- ---------------------------------------------------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS access AUTHORIZATION hdw_owner;

CREATE TABLE IF NOT EXISTS access.access_grant (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  grantee_type   text NOT NULL CHECK (grantee_type IN ('user', 'organisation')),
  -- A user is matched by Keycloak user id or username; an organisation by the token's org_id claim.
  grantee_id     text NOT NULL CHECK (grantee_id ~ '^[A-Za-z0-9._@:-]{1,100}$'),
  label          text NOT NULL DEFAULT '' CHECK (length(label) <= 200),
  -- What the grant opens: 'fhir:<ResourceType>' or 'fhir:*', 'dataset:<domain>' or 'dataset:*', 'aggregate', 'audit'.
  -- Validated against the live list by the API (GET /api/v1/access/endpoints).
  endpoints      text[] NOT NULL CHECK (cardinality(endpoints) BETWEEN 1 AND 60),
  -- The privilege level: how much of the person is shown. full = identified; coded = identified without contact
  -- details and free text; masked = no direct identifiers; deidentified = research IDs only; aggregate = mart
  -- figures only; consent = only patients who consented to this organisation.
  level          text NOT NULL CHECK (level IN ('full', 'consent', 'coded', 'masked', 'deidentified', 'aggregate')),
  purposes       text[] NOT NULL CHECK (cardinality(purposes) >= 1),
  expires_at     timestamptz NOT NULL,
  created_by     text NOT NULL,
  created_at     timestamptz NOT NULL DEFAULT now(),
  created_reason text NOT NULL CHECK (length(created_reason) BETWEEN 3 AND 500),
  revoked_at     timestamptz,
  revoked_by     text,
  revoked_reason text,
  CHECK (expires_at > created_at),
  CHECK (grantee_type = 'organisation' OR level <> 'consent'),     -- consent-level access needs an organisation
  CHECK ((revoked_at IS NULL) = (revoked_by IS NULL))
);
-- The API's lookup: the active grants of one grantee.
CREATE INDEX IF NOT EXISTS access_grant_active ON access.access_grant (grantee_type, grantee_id) WHERE revoked_at IS NULL;

COMMENT ON TABLE access.access_grant IS
  'Grants of API access to people and organisations (migration 040). Rows are never deleted: a grant is revoked, with a reason.';

GRANT USAGE ON SCHEMA access TO hdw_api;
GRANT SELECT, INSERT ON access.access_grant TO hdw_api;
GRANT UPDATE (revoked_at, revoked_by, revoked_reason) ON access.access_grant TO hdw_api;

-- ---------------------------------------------------------------------------------------------------------------
-- 2. Patient data validation
-- ---------------------------------------------------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS validation AUTHORIZATION hdw_owner;

-- The steward's decisions, one row per decision, never changed or deleted (append-only: the API login can only
-- select and insert). The latest row for a person is their current verdict.
CREATE TABLE IF NOT EXISTS validation.review (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  afya_id     text NOT NULL,
  verdict     text NOT NULL CHECK (verdict IN ('verified', 'discrepancy', 'needs_fix')),
  fields      text[] NOT NULL DEFAULT '{}',                       -- fields the steward flagged
  note        text NOT NULL DEFAULT '' CHECK (length(note) <= 2000),
  auto_diff   text[] NOT NULL DEFAULT '{}',                       -- fields the automatic comparison showed at the time
  reviewer    text NOT NULL,
  reason      text NOT NULL CHECK (length(reason) BETWEEN 3 AND 200),
  reviewed_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS review_person ON validation.review (afya_id, reviewed_at DESC);

GRANT USAGE ON SCHEMA validation TO hdw_api;
GRANT SELECT, INSERT ON validation.review TO hdw_api;

-- Normalises a value the way the curated layer does (trim, empty becomes null), so a stray space is not a mismatch.
CREATE OR REPLACE FUNCTION validation.clean(v text) RETURNS text
  LANGUAGE sql IMMUTABLE
  AS $$ SELECT nullif(trim(v), '') $$;

-- One compared field. Both values are already normalised. A sensitive field passes NULLs and reports only the status.
CREATE OR REPLACE FUNCTION validation.field(name text, source_value text, core_value text) RETURNS jsonb
  LANGUAGE sql IMMUTABLE
  AS $$
  SELECT jsonb_build_object('field', name, 'source', source_value, 'core', core_value, 'status',
    CASE WHEN source_value IS NOT DISTINCT FROM core_value THEN 'match'
         WHEN source_value IS NULL THEN 'missing_in_source'
         WHEN core_value IS NULL THEN 'missing_in_core'
         ELSE 'differs' END)
$$;

-- Every landed source row for a patient that is linked to an Afya ID, in the shape of core.patient. The staging
-- tables are looked up at run time: the demo EHR's is created by the change-capture sink and SIMBIS's by migration
-- 032, and either may not exist yet. is_current marks the row the build uses for the demographics (the most recently
-- updated one across sources, the same rule as core__patient.sql); the others are older or from another system.
CREATE OR REPLACE FUNCTION validation.source_records() RETURNS TABLE (
  afya_id text, source_system text, source_patient_id text, given_name text, family_name text, birth_date date,
  sex text, phone text, email text, address_line text, city text, home_facility_id text,
  national_id_sealed text, updated_at timestamptz, is_current boolean)
  LANGUAGE plpgsql STABLE SECURITY DEFINER
  SET search_path = pg_catalog, public
  AS $$
DECLARE parts text[] := '{}';
BEGIN
  IF to_regclass('staging.ehr_patients') IS NOT NULL THEN
    parts := array_append(parts, $q$SELECT 'ehr'::text, patient_no::text, first_name::text, last_name::text, dob::date, gender::text,
      phone::text, email::text, address::text, town::text, home_facility::text, national_id::text, updated_at::timestamptz
      FROM staging.ehr_patients$q$);
  END IF;
  IF to_regclass('staging.simbis_patients') IS NOT NULL THEN
    parts := array_append(parts, $q$SELECT 'simbis'::text, patient_no::text, first_name::text, last_name::text, dob::date, gender::text,
      phone::text, email::text, address::text, town::text, home_facility::text, national_id::text, updated_at::timestamptz
      FROM staging.simbis_patients$q$);
  END IF;
  IF cardinality(parts) = 0 THEN
    RETURN;
  END IF;
  RETURN QUERY EXECUTE
    'WITH feed(src, patient_no, first_name, last_name, dob, gender, phone, email, address, town, home_facility, national_id, updated_at) AS ('
    || array_to_string(parts, ' UNION ALL ') || '), '
    || 'linked AS (SELECT pi.patient_id AS afya, f.* FROM feed f JOIN core.patient_identifier pi '
    || 'ON pi.source_system = f.src AND pi.source_patient_id = f.patient_no) '
    || 'SELECT l.afya, l.src, l.patient_no, validation.clean(l.first_name), validation.clean(l.last_name), l.dob, '
    || $e$CASE l.gender WHEN 'M' THEN 'male' WHEN 'F' THEN 'female' WHEN 'O' THEN 'other' ELSE 'unknown' END, $e$
    || 'validation.clean(l.phone), validation.clean(l.email), validation.clean(l.address), validation.clean(l.town), '
    || 'validation.clean(l.home_facility), l.national_id, l.updated_at, '
    || '(row_number() OVER (PARTITION BY l.afya ORDER BY l.updated_at DESC, l.src, l.patient_no) = 1) FROM linked l';
END $$;

-- The queue: one row per source record that disagrees with core.patient, naming the fields (national ID is checked
-- only in compare_patient, one person at a time, because it has to be opened), plus every person with no source row.
-- A disagreement on the current record (is_current) is a build error; on another record it is a conflict between
-- systems that the steward decides. Contact details are never returned here.
CREATE OR REPLACE FUNCTION validation.patient_diffs() RETURNS TABLE (
  afya_id text, source_system text, source_patient_id text, is_current boolean, differing_fields text[],
  patient_loaded_at timestamptz)
  LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path = pg_catalog, public
  AS $$
  WITH s AS MATERIALIZED (SELECT * FROM validation.source_records())
  SELECT s.afya_id, s.source_system, s.source_patient_id, s.is_current,
         array_remove(ARRAY[
           CASE WHEN s.given_name       IS DISTINCT FROM validation.clean(c.given_name)   THEN 'given_name' END,
           CASE WHEN s.family_name      IS DISTINCT FROM validation.clean(c.family_name)  THEN 'family_name' END,
           CASE WHEN s.birth_date       IS DISTINCT FROM c.birth_date                      THEN 'birth_date' END,
           CASE WHEN s.sex              IS DISTINCT FROM c.sex                             THEN 'sex' END,
           CASE WHEN s.phone            IS DISTINCT FROM validation.clean(c.phone)         THEN 'phone' END,
           CASE WHEN s.email            IS DISTINCT FROM validation.clean(c.email)         THEN 'email' END,
           CASE WHEN s.address_line     IS DISTINCT FROM validation.clean(c.address_line)  THEN 'address_line' END,
           CASE WHEN s.city             IS DISTINCT FROM validation.clean(c.city)          THEN 'city' END,
           CASE WHEN s.home_facility_id IS DISTINCT FROM validation.clean(c.home_facility_id) THEN 'home_facility_id' END
         ], NULL) AS differing_fields,
         c.loaded_at
  FROM s JOIN core.patient c ON c.patient_id = s.afya_id
  UNION ALL
  SELECT c.patient_id, NULL, NULL, true, ARRAY['no_source_record'], c.loaded_at
  FROM core.patient c
  WHERE NOT EXISTS (SELECT 1 FROM s WHERE s.afya_id = c.patient_id)
$$;

-- One person across the layers: each linked source row against core.patient, field by field, and how many encounters
-- each layer holds. VOLATILE because opening a sealed national ID fills a cache. The national ID is compared but never
-- returned, only whether it matches. needs hdw.column_key in the session (the API's connection has it); without it the
-- national ID is reported as not_checked rather than as a mismatch.
CREATE OR REPLACE FUNCTION validation.compare_patient(p_afya text) RETURNS jsonb
  LANGUAGE plpgsql VOLATILE SECURITY DEFINER
  SET search_path = pg_catalog, public
  AS $$
DECLARE
  c        core.patient%ROWTYPE;
  r        record;
  fields   jsonb;
  sources  jsonb := '[]'::jsonb;
  keyed    boolean := governance.column_subkey('enc', false) IS NOT NULL;
  core_nid text;
  src_nid  text;
  nid      jsonb;
  stg      jsonb := '{}'::jsonb;
  n        bigint;
BEGIN
  SELECT * INTO c FROM core.patient WHERE patient_id = p_afya;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  core_nid := CASE WHEN keyed THEN validation.clean(governance.reveal(c.national_id)) END;

  FOR r IN SELECT * FROM validation.source_records() s WHERE s.afya_id = p_afya
           ORDER BY s.is_current DESC, s.source_system, s.source_patient_id LOOP
    src_nid := CASE WHEN keyed AND r.national_id_sealed IS NOT NULL
                    THEN validation.clean(governance.reveal(governance.sealed_to_protected(r.national_id_sealed))) END;
    nid := jsonb_build_object('field', 'national_id', 'hidden', true, 'status',
      CASE WHEN NOT keyed THEN 'not_checked'
           WHEN core_nid IS NOT DISTINCT FROM src_nid THEN 'match'
           WHEN src_nid IS NULL THEN 'missing_in_source'
           WHEN core_nid IS NULL THEN 'missing_in_core'
           ELSE 'differs' END);
    fields := jsonb_build_array(
      validation.field('given_name',       r.given_name,       validation.clean(c.given_name)),
      validation.field('family_name',      r.family_name,      validation.clean(c.family_name)),
      validation.field('birth_date',       r.birth_date::text, c.birth_date::text),
      validation.field('sex',              r.sex,              c.sex),
      validation.field('phone',            r.phone,            validation.clean(c.phone)),
      validation.field('email',            r.email,            validation.clean(c.email)),
      validation.field('address_line',     r.address_line,     validation.clean(c.address_line)),
      validation.field('city',             r.city,             validation.clean(c.city)),
      validation.field('home_facility_id', r.home_facility_id, validation.clean(c.home_facility_id)),
      nid);
    sources := sources || jsonb_build_array(jsonb_build_object(
      'system', r.source_system, 'source_patient_id', r.source_patient_id, 'is_current', r.is_current,
      'updated_at', r.updated_at, 'fields', fields,
      'differing', (SELECT coalesce(jsonb_agg(f ->> 'field'), '[]'::jsonb) FROM jsonb_array_elements(fields) f
                    WHERE f ->> 'status' NOT IN ('match', 'not_checked'))));
  END LOOP;

  -- Encounters landed per source system (a count of rows in the landing tables), against core.encounter.
  IF to_regclass('staging.ehr_admissions') IS NOT NULL AND to_regclass('staging.ehr_visits') IS NOT NULL THEN
    EXECUTE $q$SELECT (SELECT count(*) FROM staging.ehr_admissions a JOIN core.patient_identifier pi
                         ON pi.source_system = 'ehr' AND pi.source_patient_id = a.patient_no WHERE pi.patient_id = $1)
                     + (SELECT count(*) FROM staging.ehr_visits v JOIN core.patient_identifier pi
                         ON pi.source_system = 'ehr' AND pi.source_patient_id = v.patient_no WHERE pi.patient_id = $1)$q$
      INTO n USING p_afya;
    stg := stg || jsonb_build_object('ehr', n);
  END IF;
  IF to_regclass('staging.simbis_admissions') IS NOT NULL AND to_regclass('staging.simbis_visits') IS NOT NULL THEN
    EXECUTE $q$SELECT (SELECT count(*) FROM staging.simbis_admissions a JOIN core.patient_identifier pi
                         ON pi.source_system = 'simbis' AND pi.source_patient_id = a.patientcode WHERE pi.patient_id = $1)
                     + (SELECT count(*) FROM staging.simbis_visits v JOIN core.patient_identifier pi
                         ON pi.source_system = 'simbis' AND pi.source_patient_id = v.patientcode WHERE pi.patient_id = $1)$q$
      INTO n USING p_afya;
    stg := stg || jsonb_build_object('simbis', n);
  END IF;

  RETURN jsonb_build_object(
    'afya_id', p_afya,
    'core', jsonb_build_object('loaded_at', c.loaded_at, 'source_updated_at', c.source_updated_at,
                               'national_id_checked', keyed),
    'sources', sources,
    'counts', jsonb_build_object('encounter', jsonb_build_object(
      'staging', stg, 'core', (SELECT count(*) FROM core.encounter e WHERE e.patient_id = p_afya))));
END $$;

-- Only the API's login may call the two entry points: they read around row-level security and the sealed columns.
-- source_records() returns every person's identified fields, so it stays with the owner (the two functions above
-- call it as the owner).
REVOKE ALL ON FUNCTION validation.source_records(), validation.patient_diffs(), validation.compare_patient(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION validation.patient_diffs(), validation.compare_patient(text) TO hdw_api;
