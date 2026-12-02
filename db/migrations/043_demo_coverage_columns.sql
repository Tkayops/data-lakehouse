-- 043 The demo billing.coverages source gained coverage_type, annual_limit and annual_premium after migration 032
-- created its staging stub (source-demo/init/04_costs_insurance.sql). claims__coverage reads them, so on a
-- SIMBIS-only install (no change capture to add them) the model failed with 'column c.coverage_type does not exist'.
-- Additive and idempotent.

SET ROLE hdw_owner;

ALTER TABLE staging.billing_coverages
  ADD COLUMN IF NOT EXISTS coverage_type text,
  ADD COLUMN IF NOT EXISTS annual_limit numeric(14, 2),
  ADD COLUMN IF NOT EXISTS annual_premium numeric(14, 2);

RESET ROLE;
