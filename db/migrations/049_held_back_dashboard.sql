-- 049 Held-back data for the dashboard: the VALUES and patterns, never patient codes or record ids.
-- Five materialized views in audit (owner-only) are refreshed at the end of every dbt run; thin mart views expose them to
-- Superset (hdw_bi). Any value, test or label seen in fewer than 5 rows is folded into a "(fewer than 5 rows)" bucket
-- (the mart's usual small-count rule), since free text can identify a person.
SET ROLE hdw_owner;

CREATE MATERIALIZED VIEW audit.hb_summary AS
SELECT what, reason, source_rows::bigint AS source_rows, see FROM held_back.summary;

CREATE MATERIALIZED VIEW audit.hb_lab_value AS
WITH names AS (
  SELECT 'SMB-' || itemcode AS test_code, max(itemname) AS test_name FROM staging.simbis_resultentry_lab GROUP BY 1
), g AS (
  SELECT h.reason, h.test_code, coalesce(n.test_name, h.test_code) AS test_name, coalesce(h.unit, '') AS unit,
         CASE WHEN h.reason LIKE 'number%' THEN '(a number)'
              WHEN h.value_text IS NULL THEN '(blank)'
              ELSE left(lower(btrim(h.value_text)), 80) END AS value_text,
         count(*) AS n
  FROM held_back.lab_result h LEFT JOIN names n ON n.test_code = h.test_code
  GROUP BY 1, 2, 3, 4, 5)
SELECT reason, test_code, test_name, unit,
       CASE WHEN n < 5 THEN '(fewer than 5 rows)' ELSE value_text END AS value_text, sum(n)::bigint AS results
FROM g GROUP BY 1, 2, 3, 4, 5;

CREATE MATERIALIZED VIEW audit.hb_lab_test AS
WITH names AS (
  SELECT 'SMB-' || itemcode AS test_code, max(itemname) AS test_name FROM staging.simbis_resultentry_lab GROUP BY 1
)
SELECT h.reason, h.test_code, coalesce(n.test_name, h.test_code) AS test_name, coalesce(h.unit, '') AS unit,
       count(*)::bigint AS results,
       count(DISTINCT lower(btrim(h.value_text)))::bigint AS distinct_values,
       count(*) FILTER (WHERE h.ref_low IS NOT NULL OR h.ref_high IS NOT NULL)::bigint AS with_range,
       min(h.value_num) AS min_number, max(h.value_num) AS max_number,
       min(h.resulted_at)::date AS first_seen, max(h.resulted_at)::date AS last_seen
FROM held_back.lab_result h LEFT JOIN names n ON n.test_code = h.test_code
GROUP BY 1, 2, 3, 4 HAVING count(*) >= 5;

CREATE MATERIALIZED VIEW audit.hb_lab_month AS
SELECT date_trunc('month', resulted_at)::date AS month, reason, count(*)::bigint AS results
FROM held_back.lab_result WHERE resulted_at IS NOT NULL GROUP BY 1, 2 HAVING count(*) >= 5;

CREATE MATERIALIZED VIEW audit.hb_other AS
WITH s AS (
  SELECT 'bill' AS what, 'patient code not in the identity register' AS reason, 'facility' AS dim, coalesce(facility_id, '(blank)') AS label, total AS amount FROM held_back.invoice_no_patient
  UNION ALL SELECT 'bill', 'patient code not in the identity register', 'status', coalesce(status, '(blank)'), total FROM held_back.invoice_no_patient
  UNION ALL SELECT 'bill', 'patient code not in the identity register', 'month', coalesce(to_char(issued_at, 'YYYY-MM'), '(blank)'), total FROM held_back.invoice_no_patient
  UNION ALL SELECT 'order', reason, 'kind', kind, NULL FROM held_back.order_held
  UNION ALL SELECT 'order', reason, 'status', coalesce(status, '(blank)'), NULL FROM held_back.order_held
  UNION ALL SELECT 'order', reason, 'month', coalesce(to_char(ordered_at, 'YYYY-MM'), '(blank)'), NULL FROM held_back.order_held
  UNION ALL SELECT 'diagnosis', 'its visit did not come through', 'icd10_code', coalesce(icd10_code, '(blank)'), NULL FROM held_back.diagnosis_no_visit
  UNION ALL SELECT 'diagnosis', 'its visit did not come through', 'month', coalesce(to_char(recorded_at, 'YYYY-MM'), '(blank)'), NULL FROM held_back.diagnosis_no_visit
  UNION ALL SELECT 'visit (kept)', reason, 'facility', coalesce(facility_id, '(blank)'), NULL FROM held_back.visit_kept_with_gap
  UNION ALL SELECT 'visit (kept)', reason, 'department', coalesce(department, '(blank)'), NULL FROM held_back.visit_kept_with_gap
  UNION ALL SELECT 'visit (kept)', reason, 'doctor code', coalesce(provider_code, '(blank)'), NULL FROM held_back.visit_kept_with_gap
  UNION ALL SELECT source, 'patient code not in the identity register', 'source', source, NULL FROM held_back.no_patient_register
), g AS (SELECT what, reason, dim, label, count(*) AS n, sum(amount) AS amount FROM s GROUP BY 1, 2, 3, 4)
SELECT what, reason, dim,
       CASE WHEN n < 5 THEN '(fewer than 5 rows)' ELSE label END AS label,
       sum(n)::bigint AS source_rows, sum(amount) AS amount
FROM g GROUP BY 1, 2, 3, 4;

CREATE VIEW mart.held_back_summary    AS SELECT what, reason, source_rows FROM audit.hb_summary;
CREATE VIEW mart.held_back_lab_value  AS SELECT reason, test_code, test_name, unit, value_text, results FROM audit.hb_lab_value;
CREATE VIEW mart.held_back_lab_test   AS SELECT reason, test_code, test_name, unit, results, distinct_values, with_range,
                                                min_number, max_number, first_seen, last_seen FROM audit.hb_lab_test;
CREATE VIEW mart.held_back_lab_month  AS SELECT month, reason, results FROM audit.hb_lab_month;
CREATE VIEW mart.held_back_other      AS SELECT what, reason, dim, label, source_rows, amount FROM audit.hb_other;
GRANT SELECT ON mart.held_back_summary, mart.held_back_lab_value, mart.held_back_lab_test, mart.held_back_lab_month,
                mart.held_back_other TO hdw_bi, hdw_api, hdw_ml;
