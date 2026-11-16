-- 010 Read-only login for the Prometheus exporter: server statistics plus the audit tables it turns into metrics.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hdw_monitor') THEN
    CREATE ROLE hdw_monitor NOLOGIN;
  END IF;
END $$;
GRANT pg_monitor TO hdw_monitor;
GRANT CONNECT ON DATABASE hdw TO hdw_monitor;
GRANT USAGE ON SCHEMA audit TO hdw_monitor;
GRANT SELECT ON audit.provenance, audit.pipeline_run, audit.dq_result, audit.audit_event TO hdw_monitor;
