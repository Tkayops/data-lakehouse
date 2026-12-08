-- 047 QA / data-quality audit view: for every validation rule, whether it passed, and whether it can block publishing
-- or is a warning-only rule (severity: warn in schema.yml). Adds columns to the 046 table; nothing else changes.
SET ROLE hdw_owner;

ALTER TABLE audit.validation_result ADD COLUMN IF NOT EXISTS severity text;      -- error | warn (the rule's configured severity)
ALTER TABLE audit.validation_result ADD COLUMN IF NOT EXISTS column_name text;   -- the column a rule checks, when it has one

CREATE VIEW mart.pipeline_qa_audit AS
SELECT v.target AS table_name,
       v.column_name,
       v.rule_type,
       v.rule,
       coalesce(v.severity, 'error') AS severity,
       v.status,
       v.failing_rows,
       CASE
         WHEN v.status = 'pass' AND coalesce(v.severity, 'error') = 'error' THEN 'PASSED'
         WHEN v.status = 'pass'                                             THEN 'PASSED (warning-only rule)'
         WHEN v.status = 'warn'                                             THEN 'FAILED, WARNING ONLY: did not block publish'
         WHEN v.status = 'fail'                                             THEN 'FAILED: blocked publish'
         ELSE 'ERROR: ' || v.status
       END AS outcome,
       v.message,
       v.run_at
  FROM audit.validation_result v
 WHERE v.kind = 'rule'
   AND v.invocation_id = (SELECT invocation_id FROM audit.validation_result WHERE kind = 'rule' ORDER BY id DESC LIMIT 1);

GRANT SELECT ON mart.pipeline_qa_audit TO hdw_bi, hdw_api, hdw_ml;
