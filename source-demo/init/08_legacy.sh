#!/bin/bash
# Whiteboard: a source that cannot do change capture. An old bed board (schema "legacy", outside the Debezium
# publication) that NiFi polls instead (pipeline/nifi). One row per bed in ehr.wards; its updated_at moves on every
# change, which is what NiFi's incremental query follows. Fictional data.
# Runs after 07 on a new volume. Safe to re-run on an existing demo source (it regenerates its own rows):
#   docker compose exec -T source-ehr bash /docker-entrypoint-initdb.d/08_legacy.sh
# The read-only login nifi_reader gets its password from NIFI_SOURCE_PASSWORD (\getenv, so it is in no command line).
set -euo pipefail
export NIFI_SOURCE_PASSWORD="${NIFI_SOURCE_PASSWORD:-}"   # empty: the role exists but cannot sign in
psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER:-postgres}" --dbname "${POSTGRES_DB:-source}" <<'SQL'
\getenv pw NIFI_SOURCE_PASSWORD
BEGIN;
SELECT 'CREATE ROLE nifi_reader LOGIN' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'nifi_reader') \gexec
SELECT format('ALTER ROLE nifi_reader WITH LOGIN PASSWORD %L', :'pw') WHERE :'pw' <> '' \gexec

CREATE SCHEMA IF NOT EXISTS legacy;
CREATE TABLE IF NOT EXISTS legacy.bed_status (
  bed_id        text PRIMARY KEY,               -- facility-ward-number, e.g. F001-MED-012
  facility_code text NOT NULL,
  ward          text NOT NULL,
  status        text NOT NULL CHECK (status IN ('occupied', 'free', 'cleaning', 'blocked')),
  patient_no    text,                           -- the EHR patient number, when occupied
  updated_at    timestamptz NOT NULL DEFAULT now());
CREATE INDEX IF NOT EXISTS bed_status_updated_at ON legacy.bed_status (updated_at);

CREATE OR REPLACE FUNCTION legacy.touch() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at := now(); RETURN NEW; END $$;
DROP TRIGGER IF EXISTS bed_status_touch ON legacy.bed_status;
CREATE TRIGGER bed_status_touch BEFORE UPDATE ON legacy.bed_status FOR EACH ROW EXECUTE FUNCTION legacy.touch();

DELETE FROM legacy.bed_status;
WITH beds AS MATERIALIZED (
  SELECT w.facility_code, w.ward, n, random() AS r
  FROM ehr.wards w CROSS JOIN LATERAL generate_series(1, w.beds) AS n),
patients AS MATERIALIZED (
  SELECT home_facility, patient_no, row_number() OVER (PARTITION BY home_facility ORDER BY random()) AS k,
         count(*) OVER (PARTITION BY home_facility) AS total
  FROM ehr.patients),
numbered AS MATERIALIZED (
  SELECT b.*, row_number() OVER (PARTITION BY b.facility_code ORDER BY b.r) AS k FROM beds b)
INSERT INTO legacy.bed_status (bed_id, facility_code, ward, status, patient_no, updated_at)
SELECT format('%s-%s-%s', b.facility_code, upper(left(b.ward, 3)), lpad(b.n::text, 3, '0')), b.facility_code, b.ward,
       CASE WHEN b.r < 0.72 THEN 'occupied' WHEN b.r < 0.90 THEN 'free' WHEN b.r < 0.97 THEN 'cleaning' ELSE 'blocked' END,
       CASE WHEN b.r < 0.72 THEN p.patient_no END,
       now() - (b.r * interval '2 days')
FROM numbered b
LEFT JOIN patients p ON p.home_facility = b.facility_code AND p.k = 1 + (b.k - 1) % greatest(p.total, 1);

GRANT USAGE ON SCHEMA legacy TO nifi_reader;
GRANT SELECT ON legacy.bed_status TO nifi_reader;
COMMIT;
SQL
