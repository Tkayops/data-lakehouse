-- 046 Pipeline dashboard: record what each dbt run built and which validation rules passed or failed,
-- and expose it (counts and rule names only, no patient data) as mart views for Superset.
SET ROLE hdw_owner;

-- One row per rule (dbt test, build step or SIMBIS hold-back reason) per dbt invocation.
CREATE TABLE audit.validation_result (
  id            bigserial PRIMARY KEY,
  invocation_id text        NOT NULL,
  run_at        timestamptz NOT NULL DEFAULT now(),
  kind          text        NOT NULL CHECK (kind IN ('rule', 'build', 'held_back')),
  rule          text        NOT NULL,   -- test name, model name, or hold-back reason
  rule_type     text,                   -- not_null, unique, relationships, accepted_values, ... (kind = 'rule')
  target        text,                   -- the table the rule checks
  status        text        NOT NULL,   -- pass, fail, warn, error, skipped, success
  failing_rows  bigint      NOT NULL DEFAULT 0,
  message       text
);
CREATE INDEX validation_result_run ON audit.validation_result (invocation_id);

-- Rows each run built, and what is in the live table (before and after publishing).
CREATE TABLE audit.table_count (
  invocation_id text        NOT NULL,
  run_at        timestamptz NOT NULL DEFAULT now(),
  table_name    text        NOT NULL,
  build_rows    bigint,
  live_rows     bigint,
  published     boolean     NOT NULL DEFAULT false,
  PRIMARY KEY (invocation_id, table_name)
);

-- The latest invocation that recorded any rules.
CREATE VIEW mart.pipeline_validation_latest AS
SELECT v.kind, v.rule, v.rule_type, v.target, v.status, v.failing_rows, v.message, v.run_at
  FROM audit.validation_result v
 WHERE v.invocation_id = (SELECT invocation_id FROM audit.validation_result ORDER BY id DESC LIMIT 1);

-- Pass/fail totals per run, newest 30 runs.
CREATE VIEW mart.pipeline_validation_history AS
SELECT invocation_id, min(run_at) AS run_at,
       count(*) FILTER (WHERE kind = 'rule')                              AS rules,
       count(*) FILTER (WHERE kind = 'rule' AND status = 'pass')          AS passed,
       count(*) FILTER (WHERE kind = 'rule' AND status = 'fail')         AS failed,
       count(*) FILTER (WHERE kind = 'rule' AND status = 'warn')         AS warned,
       count(*) FILTER (WHERE kind = 'rule' AND status IN ('error', 'skipped')) AS errored,
       count(*) FILTER (WHERE kind = 'build' AND status = 'success')     AS tables_built
  FROM audit.validation_result
 WHERE invocation_id IN (SELECT invocation_id FROM audit.validation_result GROUP BY 1 ORDER BY max(id) DESC LIMIT 30)
 GROUP BY invocation_id;

-- Rows that came in per table: the latest count recorded for each table.
CREATE VIEW mart.pipeline_ingest AS
SELECT DISTINCT ON (c.table_name) c.table_name, split_part(c.table_name, '.', 1) AS domain,
       c.build_rows, c.live_rows, c.published, c.run_at
  FROM audit.table_count c
 ORDER BY c.table_name, c.run_at DESC;

-- Source rows a run held back or placed on a placeholder, with counts only.
CREATE VIEW mart.pipeline_held_back AS
SELECT rule AS reason, failing_rows AS source_rows, run_at
  FROM audit.validation_result
 WHERE kind = 'held_back'
   AND invocation_id = (SELECT invocation_id FROM audit.validation_result WHERE kind = 'held_back' ORDER BY id DESC LIMIT 1);

GRANT SELECT ON mart.pipeline_validation_latest, mart.pipeline_validation_history,
                mart.pipeline_ingest, mart.pipeline_held_back TO hdw_bi, hdw_api, hdw_ml;
GRANT SELECT ON audit.validation_result, audit.table_count TO hdw_monitor;
