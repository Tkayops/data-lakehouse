-- 021 Audit of direct database sessions (pgAudit). The Data API audits every request itself (FHIR AuditEvent), so
-- pgAudit covers what bypasses it: people and jobs connecting straight to the warehouse. Set per login, so the
-- pipeline's bulk writes do not flood the log. Statements are logged without their parameter values. The log goes
-- to the warehouse's own log (docker compose logs warehouse), one line per statement and table:
--   AUDIT: SESSION,<n>,<n>,<class>,<command>,<object type>,<object>,<statement>,<not logged>
-- with the login, database, application and client address in the line prefix.

CREATE EXTENSION IF NOT EXISTS pgaudit;

-- Administrators: everything they run.
ALTER ROLE postgres SET pgaudit.log = 'all';
-- Data scientists' notebooks and jobs (de-identified zones, read-only): every read, so who looked at what is on record.
ALTER ROLE hdw_ml SET pgaudit.log = 'read';
-- The auditor login reads the audit trail: those reads are audited too.
ALTER ROLE hdw_auditor SET pgaudit.log = 'read';
-- dbt and the migrations: schema and permission changes (not the row-level writes of every publish).
-- hdw_dbt is normally created by db/migrate.sh after the migrations, so on a fresh database it does not exist yet.
-- Create it here if missing (same definition as migrate.sh, which sets its password afterwards).
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hdw_dbt') THEN
    CREATE ROLE hdw_dbt LOGIN IN ROLE hdw_owner;
  END IF;
END $$;
ALTER ROLE hdw_dbt SET pgaudit.log = 'ddl, role';
-- The dashboards' login: what was queried.
ALTER ROLE hdw_bi SET pgaudit.log = 'read';
