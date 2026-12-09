-- 050 Full held-back rows in Superset, for chosen roles only.
-- Superset's normal login (hdw_bi) stays limited to the de-identified mart. This adds a SECOND, separate login that can
-- read ONLY the held_back schema (full rows with patient codes), and every read is pgAudit-logged. Superset registers it
-- as its own connection ("HDW held back") and only the Keycloak role data_quality (and Admin) get its datasets.
-- No password here: db/migrate.sh sets it from HDW_HELDBACK_PASSWORD, only when that variable is set.
SET ROLE hdw_owner;

-- Everything the held-back datasets show, in one row per source record (full values, with patient and visit codes).
CREATE OR REPLACE VIEW held_back.lab_result_full AS
SELECT h.reason, e.row_key, e.patientcode, e.patientvisitcode, e.itemcode, e.itemname, e.resultvalue, e.unit,
       e.referencerange, e.sampleid, e.resultstatus, e.ordered_at, e.resulted_at
FROM held_back.lab_result h
JOIN staging.simbis_resultentry_lab e ON 'simbis:labr:' || e.row_key = h.result_id;

RESET ROLE;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hdw_heldback') THEN
    CREATE ROLE hdw_heldback NOLOGIN;
  END IF;
END $$;
GRANT CONNECT ON DATABASE hdw TO hdw_heldback;
ALTER ROLE hdw_heldback SET pgaudit.log = 'read';
ALTER ROLE hdw_heldback SET default_transaction_read_only = on;
ALTER ROLE hdw_heldback SET statement_timeout = '120s';

SET ROLE hdw_owner;
GRANT USAGE ON SCHEMA held_back TO hdw_heldback;
GRANT SELECT ON ALL TABLES IN SCHEMA held_back TO hdw_heldback;
-- Nothing else: no mart, core, staging, audit or any other schema.
