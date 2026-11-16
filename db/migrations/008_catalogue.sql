-- 008 Dataset catalogue. The API only exposes what is listed here, and masks columns by their PII tag.
-- governance.refresh_catalog() runs after every migration and after every dbt build.
SET ROLE hdw_owner;

CREATE FUNCTION governance.pii_tag(schema_name text, table_name text, column_name text) RETURNS text
  LANGUAGE sql IMMUTABLE
  AS $$
    SELECT CASE
      WHEN column_name = 'patient_id' THEN 'patient_id'
      WHEN column_name IN ('note', 'denial_reason') THEN 'free_text'
      WHEN schema_name = 'core' AND table_name = 'patient' THEN
        CASE column_name
          WHEN 'given_name' THEN 'name'      WHEN 'family_name' THEN 'name'
          WHEN 'national_id' THEN 'national_id'
          WHEN 'phone' THEN 'phone'          WHEN 'email' THEN 'email'
          WHEN 'address_line' THEN 'address' WHEN 'city' THEN 'address'
          WHEN 'birth_date' THEN 'birth_date'
        END
      WHEN schema_name = 'claims' AND table_name = 'coverage' AND column_name = 'member_number' THEN 'national_id'
      WHEN schema_name = 'core' AND table_name = 'patient_identifier' AND column_name = 'source_patient_id' THEN 'national_id'
    END
  $$;

CREATE FUNCTION governance.refresh_catalog() RETURNS integer
  LANGUAGE plpgsql
  AS $$
DECLARE
  exposed constant text[] := ARRAY['core', 'clinical_inpatient', 'clinical_outpatient', 'claims', 'finance', 'sales', 'procurement', 'mart'];
  time_cols constant text[] := ARRAY['admitted_at', 'scheduled_at', 'submitted_at', 'issued_at', 'paid_at', 'ordered_at',
                                     'received_at', 'observed_at', 'recorded_at', 'posted_on', 'as_of', 'started_at', 'month'];
  filter_cols constant text[] := ARRAY['patient_id', 'facility_id', 'encounter_id', 'encounter_class', 'status', 'payer_org',
                                       'claim_id', 'invoice_id', 'customer_id', 'vendor_id', 'product_id', 'po_id', 'department',
                                       'ward', 'region', 'channel', 'category', 'cost_center', 'account_code', 'icd10_code'];
  n integer;
BEGIN
  DROP TABLE IF EXISTS pg_temp.cat_rel, pg_temp.cat_col;
  CREATE TEMP TABLE cat_rel ON COMMIT DROP AS
  SELECT n.nspname AS schema_name, c.relname AS table_name, c.oid AS relid, c.relkind
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = ANY (exposed) AND c.relkind IN ('r', 'p', 'v', 'm') AND NOT c.relispartition
     AND NOT (n.nspname = 'core' AND c.relname = 'date_dim');

  CREATE TEMP TABLE cat_col ON COMMIT DROP AS
  SELECT r.schema_name, r.table_name, a.attname::text AS column_name, format_type(a.atttypid, a.atttypmod) AS data_type, a.attnum AS ordinal
    FROM cat_rel r JOIN pg_attribute a ON a.attrelid = r.relid
   WHERE a.attnum > 0 AND NOT a.attisdropped;

  INSERT INTO governance.dataset AS d (dataset, domain, kind, source_domains, key_columns, time_column, filterable_columns)
  SELECT r.schema_name || '.' || r.table_name,
         r.schema_name,
         CASE WHEN r.schema_name = 'mart' THEN 'aggregate' ELSE 'dataset' END,
         CASE WHEN r.schema_name <> 'mart' THEN '{}'::text[]
              WHEN r.table_name LIKE 'inpatient%' THEN ARRAY['clinical_inpatient']
              WHEN r.table_name LIKE 'outpatient%' THEN ARRAY['clinical_outpatient']
              WHEN r.table_name LIKE 'claims%' THEN ARRAY['claims']
              WHEN r.table_name LIKE 'finance%' THEN ARRAY['finance']
              WHEN r.table_name LIKE 'sales%' THEN ARRAY['sales']
              WHEN r.table_name LIKE 'procurement%' THEN ARRAY['procurement']
              ELSE ARRAY['clinical_inpatient', 'clinical_outpatient', 'claims', 'finance', 'sales', 'procurement'] END,
         coalesce(
           (SELECT array_agg(a.attname::text ORDER BY k.ord)
              FROM pg_index i
              CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, ord)
              JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
             WHERE i.indrelid = r.relid AND i.indisprimary),
           -- Views have no primary key: their grain is the non-measure columns.
           (SELECT array_agg(c.column_name ORDER BY c.ordinal) FROM cat_col c
             WHERE c.schema_name = r.schema_name AND c.table_name = r.table_name
               AND c.data_type NOT IN ('numeric', 'integer', 'bigint', 'double precision', 'real', 'smallint')
               AND c.data_type NOT LIKE 'numeric(%'),
           '{}'),
         (SELECT t.col FROM unnest(time_cols) WITH ORDINALITY AS t(col, ord)
           WHERE EXISTS (SELECT 1 FROM cat_col c WHERE c.schema_name = r.schema_name AND c.table_name = r.table_name AND c.column_name = t.col)
           ORDER BY t.ord LIMIT 1),
         coalesce((SELECT array_agg(c.column_name ORDER BY c.ordinal) FROM cat_col c
                    WHERE c.schema_name = r.schema_name AND c.table_name = r.table_name
                      AND (c.column_name = ANY (filter_cols) OR c.column_name = ANY (time_cols))), '{}')
    FROM cat_rel r
  ON CONFLICT (dataset) DO UPDATE
    SET domain = EXCLUDED.domain, kind = EXCLUDED.kind, source_domains = EXCLUDED.source_domains,
        key_columns = EXCLUDED.key_columns, time_column = EXCLUDED.time_column,
        filterable_columns = EXCLUDED.filterable_columns;

  DELETE FROM governance.dataset d
   WHERE NOT EXISTS (SELECT 1 FROM cat_rel r WHERE r.schema_name || '.' || r.table_name = d.dataset);

  DELETE FROM governance.dataset_column;
  INSERT INTO governance.dataset_column (dataset, column_name, data_type, ordinal, pii_tag)
  SELECT c.schema_name || '.' || c.table_name, c.column_name, c.data_type, c.ordinal,
         governance.pii_tag(c.schema_name, c.table_name, c.column_name)
    FROM cat_col c;

  SELECT count(*) INTO n FROM governance.dataset;
  RETURN n;
END $$;

SELECT governance.refresh_catalog();
