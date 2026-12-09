-- Rolls back migrations 046, 047 and 048 only. Touches nothing else: no rule, role, grant or policy outside these objects.
-- Run:  docker compose exec -T warehouse psql -U postgres -d hdw -f - < db/rollback/046_to_048_audit_down.sql
SET ROLE hdw_owner;
DROP SCHEMA IF EXISTS held_back CASCADE;
DROP VIEW IF EXISTS mart.pipeline_qa_audit, mart.pipeline_validation_latest, mart.pipeline_validation_history, mart.pipeline_ingest, mart.pipeline_held_back;
DROP TABLE IF EXISTS audit.validation_result, audit.table_count;
RESET ROLE;
DELETE FROM public.schema_migration WHERE version IN ('046_pipeline_dashboard.sql', '047_pipeline_qa_audit.sql', '048_held_back.sql');
