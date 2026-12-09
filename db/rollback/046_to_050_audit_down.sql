-- Rolls back migrations 046 to 050 only. Touches nothing else: no rule, role, grant or policy outside these objects.
-- Run:  docker compose exec -T warehouse psql -U postgres -d hdw -f - < db/rollback/046_to_048_audit_down.sql
SET ROLE hdw_owner;
DROP VIEW IF EXISTS held_back.lab_result_full;
DROP VIEW IF EXISTS mart.held_back_summary, mart.held_back_lab_value, mart.held_back_lab_test, mart.held_back_lab_month, mart.held_back_other;
DROP MATERIALIZED VIEW IF EXISTS audit.hb_summary, audit.hb_lab_value, audit.hb_lab_test, audit.hb_lab_month, audit.hb_other;
DROP SCHEMA IF EXISTS held_back CASCADE;
DROP VIEW IF EXISTS mart.pipeline_qa_audit, mart.pipeline_validation_latest, mart.pipeline_validation_history, mart.pipeline_ingest, mart.pipeline_held_back;
DROP TABLE IF EXISTS audit.validation_result, audit.table_count;
RESET ROLE;
DROP OWNED BY hdw_heldback;
DROP ROLE IF EXISTS hdw_heldback;
DELETE FROM public.schema_migration WHERE version IN ('046_pipeline_dashboard.sql', '047_pipeline_qa_audit.sql', '048_held_back.sql', '049_held_back_dashboard.sql', '050_held_back_superset_login.sql');
