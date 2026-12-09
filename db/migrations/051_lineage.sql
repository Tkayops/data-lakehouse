-- 051 Lineage: tables in vs tables out, rows in vs rows out, columns in vs columns out, and what changed between runs.
-- Each dbt run records, from dbt's own graph, which source tables feed which output table, how many rows each holds,
-- and each relation's columns. Names and counts only: no row contents. Read-only mart views expose them to Superset.
-- Roll back: db/rollback/051_lineage_down.sql, or run dbt with --vars '{record_lineage: false}' to stop recording.
SET ROLE hdw_owner;

CREATE TABLE audit.lineage_edge (
  id              bigserial PRIMARY KEY,
  invocation_id   text        NOT NULL,
  run_at          timestamptz NOT NULL DEFAULT now(),
  model           text        NOT NULL,
  source_kind     text        NOT NULL,      -- source (staging or live table) | model (another build table)
  source_relation text        NOT NULL,      -- schema.table read
  target_relation text        NOT NULL,      -- schema.table produced (build.x, or mart.x)
  live_relation   text                       -- the live table it publishes into, when it has one
);
CREATE INDEX lineage_edge_run ON audit.lineage_edge (invocation_id);

CREATE TABLE audit.lineage_rows (
  invocation_id text   NOT NULL,
  relation      text   NOT NULL,
  rows          bigint NOT NULL,
  PRIMARY KEY (invocation_id, relation)
);

CREATE TABLE audit.lineage_column (
  invocation_id text    NOT NULL,
  relation      text    NOT NULL,
  column_name   text    NOT NULL,
  data_type     text,
  ordinal       integer,
  PRIMARY KEY (invocation_id, relation, column_name)
);

-- The latest run that recorded lineage.
CREATE VIEW audit.lineage_latest AS
SELECT invocation_id FROM audit.lineage_edge GROUP BY invocation_id ORDER BY max(run_at) DESC LIMIT 1;

-- TABLES IN vs OUT: one row per source -> output link, with the rows each holds. The difference is approximate for
-- joins and unions (an output can read several sources); it still shows where rows disappear.
CREATE VIEW mart.lineage_tables AS
SELECT e.model, e.source_kind, e.source_relation AS table_in, e.target_relation AS table_out, e.live_relation AS live_table,
       ri.rows AS rows_in, ro.rows AS rows_out, rl.rows AS rows_live,
       ri.rows - ro.rows AS difference,
       round(100.0 * (ri.rows - ro.rows) / nullif(ri.rows, 0), 1) AS difference_pct,
       e.run_at
FROM audit.lineage_edge e
JOIN audit.lineage_latest l USING (invocation_id)
LEFT JOIN audit.lineage_rows ri ON ri.invocation_id = e.invocation_id AND ri.relation = e.source_relation
LEFT JOIN audit.lineage_rows ro ON ro.invocation_id = e.invocation_id AND ro.relation = e.target_relation
LEFT JOIN audit.lineage_rows rl ON rl.invocation_id = e.invocation_id AND rl.relation = e.live_relation;

-- Per output table: all the tables feeding it, rows in (sum) vs rows out.
CREATE VIEW mart.lineage_tables_by_output AS
SELECT table_out, live_table, count(*) AS inputs, sum(rows_in) AS rows_in_total, max(rows_out) AS rows_out,
       sum(rows_in) - max(rows_out) AS difference,
       round(100.0 * (sum(rows_in) - max(rows_out)) / nullif(sum(rows_in), 0), 1) AS difference_pct
FROM mart.lineage_tables GROUP BY table_out, live_table;

-- COLUMNS IN vs OUT, by name: carried (same name in a source), new/derived/renamed in the output, or in a source only.
-- Renames cannot be seen from names alone, so a rename shows as one "source only" plus one "output only" column.
CREATE VIEW mart.lineage_columns AS
WITH latest AS (SELECT invocation_id FROM audit.lineage_latest),
edges AS (SELECT DISTINCT e.target_relation, e.source_relation FROM audit.lineage_edge e JOIN latest USING (invocation_id)),
cols AS (SELECT c.relation, c.column_name, c.data_type FROM audit.lineage_column c JOIN latest USING (invocation_id)),
tcols AS (SELECT DISTINCT ed.target_relation, c.column_name, c.data_type FROM edges ed JOIN cols c ON c.relation = ed.target_relation),
scols AS (SELECT DISTINCT ed.target_relation, ed.source_relation, c.column_name, c.data_type FROM edges ed JOIN cols c ON c.relation = ed.source_relation)
SELECT t.target_relation AS table_out, t.column_name, t.data_type,
       CASE WHEN EXISTS (SELECT 1 FROM scols s WHERE s.target_relation = t.target_relation AND s.column_name = t.column_name)
            THEN 'carried (same name in a source)' ELSE 'in output only (new, derived or renamed)' END AS status,
       NULL::text AS table_in
FROM tcols t
UNION ALL
SELECT s.target_relation, s.column_name, s.data_type, 'in source only (not carried by name)', s.source_relation
FROM scols s
WHERE NOT EXISTS (SELECT 1 FROM tcols t WHERE t.target_relation = s.target_relation AND t.column_name = s.column_name);

CREATE VIEW mart.lineage_column_summary AS
SELECT table_out,
       count(*) FILTER (WHERE status LIKE 'carried%')        AS carried,
       count(*) FILTER (WHERE status LIKE 'in output only%') AS output_only,
       count(*) FILTER (WHERE status LIKE 'in source only%') AS source_only,
       count(*) FILTER (WHERE status NOT LIKE 'in source only%') AS columns_out
FROM mart.lineage_columns GROUP BY table_out;

-- WHAT CHANGED since the previous run: links, row counts and columns that were added, removed or moved.
CREATE VIEW mart.lineage_changes AS
WITH r AS (SELECT invocation_id, row_number() OVER (ORDER BY max(run_at) DESC) AS rn FROM audit.lineage_edge GROUP BY invocation_id),
cur AS (SELECT invocation_id FROM r WHERE rn = 1), prev AS (SELECT invocation_id FROM r WHERE rn = 2)
SELECT 'rows changed' AS change_type, coalesce(a.relation, b.relation) AS item, b.rows::text AS before, a.rows::text AS after,
       (coalesce(a.rows, 0) - coalesce(b.rows, 0)) AS delta
FROM (SELECT * FROM audit.lineage_rows WHERE invocation_id = (SELECT invocation_id FROM cur)) a
FULL JOIN (SELECT * FROM audit.lineage_rows WHERE invocation_id = (SELECT invocation_id FROM prev)) b ON a.relation = b.relation
WHERE a.rows IS DISTINCT FROM b.rows AND EXISTS (SELECT 1 FROM prev)
UNION ALL
SELECT CASE WHEN b.column_name IS NULL THEN 'column added' ELSE 'column removed' END,
       coalesce(a.relation, b.relation) || '.' || coalesce(a.column_name, b.column_name), b.data_type, a.data_type, NULL
FROM (SELECT * FROM audit.lineage_column WHERE invocation_id = (SELECT invocation_id FROM cur)) a
FULL JOIN (SELECT * FROM audit.lineage_column WHERE invocation_id = (SELECT invocation_id FROM prev)) b
  ON a.relation = b.relation AND a.column_name = b.column_name
WHERE (a.column_name IS NULL OR b.column_name IS NULL) AND EXISTS (SELECT 1 FROM prev)
UNION ALL
SELECT CASE WHEN b.model IS NULL THEN 'table link added' ELSE 'table link removed' END,
       coalesce(a.source_relation, b.source_relation) || ' -> ' || coalesce(a.target_relation, b.target_relation), NULL, NULL, NULL
FROM (SELECT DISTINCT model, source_relation, target_relation FROM audit.lineage_edge WHERE invocation_id = (SELECT invocation_id FROM cur)) a
FULL JOIN (SELECT DISTINCT model, source_relation, target_relation FROM audit.lineage_edge WHERE invocation_id = (SELECT invocation_id FROM prev)) b
  ON a.model = b.model AND a.source_relation = b.source_relation AND a.target_relation = b.target_relation
WHERE (a.model IS NULL OR b.model IS NULL) AND EXISTS (SELECT 1 FROM prev);

-- One row per recorded run: how the shape changed over time.
CREATE VIEW mart.lineage_history AS
SELECT e.invocation_id, min(e.run_at) AS run_at, count(*) AS links, count(DISTINCT e.target_relation) AS output_tables,
       count(DISTINCT e.source_relation) AS input_tables,
       (SELECT count(*) FROM audit.lineage_column c WHERE c.invocation_id = e.invocation_id) AS columns_recorded
FROM audit.lineage_edge e GROUP BY e.invocation_id ORDER BY min(e.run_at) DESC LIMIT 30;

GRANT SELECT ON mart.lineage_tables, mart.lineage_tables_by_output, mart.lineage_columns, mart.lineage_column_summary,
                mart.lineage_changes, mart.lineage_history TO hdw_bi, hdw_api, hdw_ml;
