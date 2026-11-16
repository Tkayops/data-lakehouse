-- 011 Iceberg catalog for the raw archive. The archiver's login owns only this schema and cannot read warehouse data.
-- Production: an Iceberg REST catalog (Apache Polaris); the pilot keeps the catalog tables here.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hdw_archiver') THEN
    CREATE ROLE hdw_archiver NOLOGIN;
  END IF;
END $$;
GRANT CONNECT ON DATABASE hdw TO hdw_archiver;
CREATE SCHEMA IF NOT EXISTS iceberg_catalog AUTHORIZATION hdw_archiver;
ALTER ROLE hdw_archiver SET search_path = iceberg_catalog;
