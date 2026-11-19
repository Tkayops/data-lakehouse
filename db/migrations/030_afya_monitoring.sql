-- 030 Monitoring for the Afya ID (029): counts only, never audit rows. Feeds three alerts (monitoring/prometheus):
--   a data steward opened a record (each one is reviewed, like break-glass); someone is guessing numbers (many
--   lookups with no match); someone is looking up many people.
SET ROLE hdw_owner;

CREATE OR REPLACE FUNCTION audit.steward_access_count(since interval DEFAULT '15 minutes')
  RETURNS bigint
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
  AS $$ SELECT count(*) FROM audit.audit_event WHERE recorded_at > now() - since AND alerts LIKE '%steward_access%' $$;

-- The most lookups one person made in the window, and the most of those that found nobody (per subject, max over all).
CREATE OR REPLACE FUNCTION audit.lookup_maxima(since interval DEFAULT '15 minutes')
  RETURNS TABLE (most_lookups bigint, most_not_found bigint)
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
  AS $$
    SELECT coalesce(max(n), 0), coalesce(max(missed), 0)
      FROM (SELECT count(*) AS n, count(*) FILTER (WHERE reasons LIKE '%not found%') AS missed
              FROM audit.audit_event
             WHERE recorded_at > now() - since AND resource_kind = 'fhir-lookup'
             GROUP BY subject_id) per_subject
  $$;

REVOKE EXECUTE ON FUNCTION audit.steward_access_count(interval), audit.lookup_maxima(interval) FROM PUBLIC;
RESET ROLE;
GRANT EXECUTE ON FUNCTION audit.steward_access_count(interval), audit.lookup_maxima(interval) TO hdw_monitor;
