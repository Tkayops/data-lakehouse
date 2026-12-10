-- Rolls back migration 052 only. Drops the one view; nothing else.
-- Run:  docker compose exec -T warehouse psql -U postgres -d hdw -f - < db/rollback/052_rejected_rows_down.sql
SET ROLE hdw_owner;
DROP VIEW IF EXISTS mart.rejected_rows;
RESET ROLE;
DELETE FROM public.schema_migration WHERE version = '052_rejected_rows.sql';
