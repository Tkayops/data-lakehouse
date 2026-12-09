-- Rolls back migration 051 (lineage) only. Touches nothing else. Run:
--   docker compose exec -T warehouse psql -U postgres -d hdw -f - < db/rollback/051_lineage_down.sql
-- To stop recording without dropping anything, run dbt with --vars '{record_lineage: false}'.
SET ROLE hdw_owner;
DROP VIEW IF EXISTS mart.lineage_history, mart.lineage_changes, mart.lineage_column_summary, mart.lineage_columns,
                    mart.lineage_tables_by_output, mart.lineage_tables;
DROP VIEW IF EXISTS audit.lineage_latest;
DROP TABLE IF EXISTS audit.lineage_column, audit.lineage_rows, audit.lineage_edge;
RESET ROLE;
DELETE FROM public.schema_migration WHERE version = '051_lineage.sql';
