-- 025 Standby replica (profile replica): the login it streams changes with. Replication only: it can read the WAL,
-- not log in to a database (pg_hba.conf allows it only for replication). migrate.sh sets its password from
-- HDW_REPLICATOR_PASSWORD.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hdw_replicator') THEN
    CREATE ROLE hdw_replicator WITH REPLICATION NOLOGIN;
  END IF;
END $$;
ALTER ROLE hdw_replicator WITH REPLICATION;
ALTER ROLE hdw_replicator SET pgaudit.log = 'none';
