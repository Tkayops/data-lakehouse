-- 009 Pseudonymous research IDs and a private schema for dimension history.
SET ROLE hdw_owner;

-- The key is written by db/migrate.sh from a secret (OpenBao in production). Nobody but the owner can read it,
-- and it never appears in dbt's compiled SQL or logs.
CREATE TABLE governance.secret (
  name  text PRIMARY KEY,
  value text NOT NULL
);
REVOKE ALL ON governance.secret FROM PUBLIC;

CREATE FUNCTION governance.research_id(patient_id text) RETURNS text
  LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path = pg_catalog, public
  AS $$
    SELECT 'R' || substr(encode(hmac(patient_id, s.value, 'sha256'), 'hex'), 1, 15)
      FROM governance.secret s WHERE s.name = 'research_key'
  $$;
REVOKE EXECUTE ON FUNCTION governance.research_id(text) FROM PUBLIC;

-- Dimension history (dbt snapshots). Not exposed to the API or dashboards.
CREATE SCHEMA IF NOT EXISTS history AUTHORIZATION hdw_owner;
