-- 001 Foundation: group roles, extensions, schemas, default privileges.
-- Runs as superuser. Login passwords are set by db/migrate.sh from secrets, never here.

DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['hdw_owner', 'hdw_loader', 'hdw_api', 'hdw_bi', 'hdw_ml', 'hdw_auditor'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('CREATE ROLE %I NOLOGIN', r);
    END IF;
  END LOOP;
  -- dbt logs in as hdw_dbt and switches to hdw_owner. Created here (not only in migrate.sh) so later migrations that
  -- configure it (021 pgAudit) work on a first-ever run; migrate.sh then gives it LOGIN and its password.
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hdw_dbt') THEN
    CREATE ROLE hdw_dbt NOLOGIN IN ROLE hdw_owner;
  END IF;
END $$;

CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

GRANT CREATE, CONNECT, TEMPORARY ON DATABASE hdw TO hdw_owner;
GRANT CONNECT ON DATABASE hdw TO hdw_loader, hdw_api, hdw_bi, hdw_ml, hdw_auditor;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;

CREATE SCHEMA IF NOT EXISTS staging AUTHORIZATION hdw_owner;
CREATE SCHEMA IF NOT EXISTS core AUTHORIZATION hdw_owner;
CREATE SCHEMA IF NOT EXISTS clinical_inpatient AUTHORIZATION hdw_owner;
CREATE SCHEMA IF NOT EXISTS clinical_outpatient AUTHORIZATION hdw_owner;
CREATE SCHEMA IF NOT EXISTS finance AUTHORIZATION hdw_owner;
CREATE SCHEMA IF NOT EXISTS sales AUTHORIZATION hdw_owner;
CREATE SCHEMA IF NOT EXISTS claims AUTHORIZATION hdw_owner;
CREATE SCHEMA IF NOT EXISTS procurement AUTHORIZATION hdw_owner;
CREATE SCHEMA IF NOT EXISTS mart AUTHORIZATION hdw_owner;
CREATE SCHEMA IF NOT EXISTS governance AUTHORIZATION hdw_owner;
CREATE SCHEMA IF NOT EXISTS audit AUTHORIZATION hdw_owner;
-- dbt builds and tests here before publishing (write-audit-publish).
CREATE SCHEMA IF NOT EXISTS build AUTHORIZATION hdw_owner;

-- The Debezium sink (hdw_loader) creates and owns the staging mirror tables; dbt (hdw_owner) reads them.
GRANT USAGE, CREATE ON SCHEMA staging TO hdw_loader;
ALTER DEFAULT PRIVILEGES FOR ROLE hdw_loader IN SCHEMA staging GRANT SELECT ON TABLES TO hdw_owner;
