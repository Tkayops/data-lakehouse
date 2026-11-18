-- 023 Retention: how long each kind of record is kept, in one table, and the job that enforces it.
--
-- governance.retention_policy is the single place the periods are set. The defaults below (7 years for access and
-- change records, 2 years for pipeline and data-quality logs, 7 days of backups) are placeholders until the data
-- protection officer confirms the periods that apply (checklist 2.7 and 2.8). Change one with, for example:
--   UPDATE governance.retention_policy SET keep = '10 years' WHERE item = 'audit.audit_event';
-- (run as an administrator; pgAudit logs it).
--
-- Who enforces what:
--   governance.apply_retention()   the tables in this database; run daily by the Airflow DAG hdw_retention_daily,
--                                  which records each run in audit.pipeline_run
--   the archiver                   the raw archive (raw.cdc_events in Iceberg), once a day
--   the backup sidecar             warehouse backups and their WAL (barman-cloud-backup-delete)

CREATE TABLE IF NOT EXISTS governance.retention_policy (
  item        text PRIMARY KEY,
  keep        interval NOT NULL CHECK (keep > interval '0'),
  enforced_by text NOT NULL,
  note        text
);

INSERT INTO governance.retention_policy (item, keep, enforced_by, note) VALUES
  ('audit.audit_event', '7 years', 'governance.apply_retention(): whole months dropped',
   'Every Data API request (FHIR AuditEvent)'),
  ('audit.provenance', '7 years', 'governance.apply_retention()', 'Publish records: what dbt published, when'),
  ('audit.pipeline_run', '2 years', 'governance.apply_retention()', 'Pipeline, backup and retention runs'),
  ('audit.dq_result', '2 years', 'governance.apply_retention()', 'Data-quality and FHIR validation results'),
  ('raw.cdc_events', '7 years', 'archiver: rows deleted, then old snapshots expired and unreferenced files removed',
   'The raw archive: every change from the sources, by archive date'),
  ('warehouse backups', '7 days', 'backup sidecar: barman-cloud-backup-delete (recovery window)',
   'Base backups and WAL in object storage'),
  ('pgaudit log', '7 years', 'not yet: needs log shipping to a log store (production, with checklist 3.7)',
   'Database session audit lines; today they live in the warehouse container log')
ON CONFLICT (item) DO NOTHING;

GRANT SELECT ON governance.retention_policy TO hdw_owner, hdw_auditor, hdw_archiver;
GRANT USAGE ON SCHEMA governance TO hdw_archiver;  -- the archiver reads its period here
GRANT USAGE ON SCHEMA audit TO hdw_archiver;
GRANT INSERT ON audit.pipeline_run TO hdw_archiver;  -- and records its retention runs

-- Monthly partitions are created a year ahead, so new rows never fall into the default partition.
CREATE OR REPLACE FUNCTION governance.ensure_month_partitions(parent regclass, months_ahead integer DEFAULT 12)
  RETURNS integer
  LANGUAGE plpgsql
  AS $$
DECLARE
  sch text; tbl text; m date; made integer := 0;
BEGIN
  SELECT n.nspname, c.relname INTO sch, tbl FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = parent;
  FOR m IN SELECT generate_series(date_trunc('month', now())::date,
                                  (date_trunc('month', now()) + make_interval(months => months_ahead))::date,
                                  interval '1 month')::date LOOP
    IF to_regclass(format('%I.%I', sch, tbl || '_' || to_char(m, 'YYYY_MM'))) IS NULL THEN
      EXECUTE format('CREATE TABLE %I.%I PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
                     sch, tbl || '_' || to_char(m, 'YYYY_MM'), parent, m, (m + interval '1 month')::date);
      made := made + 1;
    END IF;
  END LOOP;
  RETURN made;
END $$;

-- Deletes what is older than its retention period. Returns what it did, per item; dry_run only counts.
CREATE OR REPLACE FUNCTION governance.apply_retention(dry_run boolean DEFAULT false) RETURNS jsonb
  LANGUAGE plpgsql
  AS $$
DECLARE
  cutoff timestamptz;
  p record;
  upper_bound timestamptz;
  n bigint;
  dropped text[] := '{}';
  rows_in_dropped bigint := 0;
  out jsonb := '{}';
BEGIN
  -- Access log: drop whole monthly partitions that ended before the cut-off, then trim the default partition.
  SELECT now() - keep INTO cutoff FROM governance.retention_policy WHERE item = 'audit.audit_event';
  FOR p IN SELECT c.oid::regclass AS part, pg_get_expr(c.relpartbound, c.oid) AS bound
             FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
            WHERE i.inhparent = 'audit.audit_event'::regclass LOOP
    CONTINUE WHEN p.bound = 'DEFAULT';
    upper_bound := substring(p.bound FROM 'TO \(''([^'']+)''\)')::timestamptz;
    IF upper_bound <= cutoff THEN
      EXECUTE format('SELECT count(*) FROM %s', p.part) INTO n;
      rows_in_dropped := rows_in_dropped + n;
      dropped := dropped || p.part::text;
      IF NOT dry_run THEN
        EXECUTE format('DROP TABLE %s', p.part);
      END IF;
    END IF;
  END LOOP;
  IF dry_run THEN
    SELECT count(*) INTO n FROM audit.audit_event_default WHERE recorded_at < cutoff;
  ELSE
    DELETE FROM audit.audit_event_default WHERE recorded_at < cutoff;
    GET DIAGNOSTICS n = ROW_COUNT;
  END IF;
  out := out || jsonb_build_object('audit.audit_event', jsonb_build_object(
    'older_than', cutoff, 'partitions_dropped', to_jsonb(dropped), 'rows_deleted', rows_in_dropped + n,
    'partitions_created', CASE WHEN dry_run THEN 0 ELSE governance.ensure_month_partitions('audit.audit_event') END));

  -- Plain tables: delete rows older than the cut-off.
  FOR p IN SELECT * FROM (VALUES ('audit.provenance', 'recorded_at'), ('audit.pipeline_run', 'started_at'),
                                 ('audit.dq_result', 'checked_at')) v(item, col) LOOP
    SELECT now() - keep INTO cutoff FROM governance.retention_policy WHERE item = p.item;
    IF dry_run THEN
      EXECUTE format('SELECT count(*) FROM %s WHERE %I < $1', p.item, p.col) INTO n USING cutoff;
    ELSE
      EXECUTE format('DELETE FROM %s WHERE %I < $1', p.item, p.col) USING cutoff;
      GET DIAGNOSTICS n = ROW_COUNT;
    END IF;
    out := out || jsonb_build_object(p.item, jsonb_build_object('older_than', cutoff, 'rows_deleted', n));
  END LOOP;

  -- Not retention, but the same daily housekeeping: vitals are partitioned by month too.
  IF NOT dry_run THEN
    out := out || jsonb_build_object('clinical_inpatient.observation', jsonb_build_object(
      'partitions_created', governance.ensure_month_partitions('clinical_inpatient.observation')));
  END IF;
  RETURN out || jsonb_build_object('dry_run', dry_run);
END $$;

ALTER FUNCTION governance.ensure_month_partitions(regclass, integer) OWNER TO hdw_owner;
ALTER FUNCTION governance.apply_retention(boolean) OWNER TO hdw_owner;
REVOKE ALL ON FUNCTION governance.ensure_month_partitions(regclass, integer), governance.apply_retention(boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION governance.ensure_month_partitions(regclass, integer), governance.apply_retention(boolean) TO hdw_owner;
