-- 013 ML zone: de-identified, consent-filtered training data for data scientists (phase 2).
-- hdw_ml is the login JupyterHub notebooks and training jobs use. It now reads the ml and mart schemas only.
-- Until now it could read every identifiable table, for a planned lakehouse mirror; that access is withdrawn here.

-- Guard rails for notebook queries (needs superuser, so before SET ROLE).
ALTER ROLE hdw_ml CONNECTION LIMIT 20;
ALTER ROLE hdw_ml SET statement_timeout = '5min';
ALTER ROLE hdw_ml SET idle_in_transaction_session_timeout = '10min';
ALTER ROLE hdw_ml SET default_transaction_read_only = on;

SET ROLE hdw_owner;

CREATE SCHEMA IF NOT EXISTS ml AUTHORIZATION hdw_owner;

-- Withdraw identifiable access ------------------------------------------------------------------------
DO $$
DECLARE t record;
BEGIN
  FOR t IN SELECT format('%I.%I', schemaname, tablename) AS tbl FROM pg_policies WHERE policyname = 'ml_mirror' LOOP
    EXECUTE format('DROP POLICY ml_mirror ON %s', t.tbl);
  END LOOP;
END $$;
REVOKE SELECT ON ALL TABLES IN SCHEMA core, clinical_inpatient, clinical_outpatient, claims, finance, sales, procurement
  FROM hdw_ml;
ALTER DEFAULT PRIVILEGES FOR ROLE hdw_owner IN SCHEMA core, clinical_inpatient, clinical_outpatient, claims, finance, sales, procurement
  REVOKE SELECT ON TABLES FROM hdw_ml;
REVOKE USAGE ON SCHEMA core, clinical_inpatient, clinical_outpatient, claims, finance, sales, procurement, governance
  FROM hdw_ml;

-- The ML zone: built by dbt (pipeline/dbt/models/ml) from the published tables ------------------------
GRANT USAGE ON SCHEMA ml TO hdw_ml;
ALTER DEFAULT PRIVILEGES FOR ROLE hdw_owner IN SCHEMA ml GRANT SELECT ON TABLES TO hdw_ml;
GRANT USAGE ON SCHEMA mart TO hdw_ml;
GRANT SELECT ON ALL TABLES IN SCHEMA mart TO hdw_ml;

-- Pseudonymous stay key: the same keyed hash as research_id, domain-separated so a stay key can never
-- equal a research ID. Only the warehouse can turn it back into an encounter.
CREATE FUNCTION governance.stay_key(encounter_id text) RETURNS text
  LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path = pg_catalog, public
  AS $$
    SELECT 'S' || substr(encode(hmac('stay:' || encounter_id, s.value, 'sha256'), 'hex'), 1, 15)
      FROM governance.secret s WHERE s.name = 'research_key'
  $$;
REVOKE EXECUTE ON FUNCTION governance.stay_key(text) FROM PUBLIC;
