-- 027 Audit search (profile audit-search, compose/audit-search.yml): the database session audit now has a retention
-- enforcer. Fluent Bit ships the pgAudit lines to OpenSearch, whose ISM policy hdw-audit-retention deletes them after
-- 7 years; the warehouse itself keeps a week of log files (volume warehouse-logs).
UPDATE governance.retention_policy
   SET enforced_by = 'OpenSearch ISM policy hdw-audit-retention (profile audit-search): deleted after 7 years; '
                     || 'the warehouse keeps 7 days of log files',
       note = 'Database session audit lines (pgAudit), searchable with GET /api/v1/audit/search'
 WHERE item = 'pgaudit log';
