-- 012 Least privilege for monitoring: the exporter gets counts only, never audit rows (which hold patient IDs).
SET ROLE hdw_owner;
CREATE INDEX IF NOT EXISTS audit_event_recorded_at ON audit.audit_event (recorded_at);

CREATE FUNCTION audit.event_counts(since interval DEFAULT '15 minutes')
  RETURNS TABLE (outcome text, events bigint)
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
  AS $$
    SELECT o.outcome, count(e.event_id)
      FROM (VALUES ('success'), ('denied'), ('error')) AS o (outcome)
      LEFT JOIN audit.audit_event e ON e.outcome = o.outcome AND e.recorded_at > now() - since
     GROUP BY o.outcome
  $$;

CREATE FUNCTION audit.break_glass_count(since interval DEFAULT '15 minutes')
  RETURNS bigint
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
  AS $$ SELECT count(*) FROM audit.audit_event WHERE recorded_at > now() - since AND alerts LIKE '%break_glass%' $$;

REVOKE EXECUTE ON FUNCTION audit.event_counts(interval), audit.break_glass_count(interval) FROM PUBLIC;
RESET ROLE;
GRANT EXECUTE ON FUNCTION audit.event_counts(interval), audit.break_glass_count(interval) TO hdw_monitor;
REVOKE SELECT ON audit.audit_event FROM hdw_monitor;
