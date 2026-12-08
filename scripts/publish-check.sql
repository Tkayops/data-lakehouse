-- Pre-publish check: tests every rule of the live tables against what the last build produced, and lists EVERY
-- failure with a count (the publish itself stops at the first one). Read-only: it only runs SELECTs.
--   docker compose exec -T warehouse psql -U postgres -d hdw -X -f - < scripts/publish-check.sql
-- Rules checked, for each of the 53 published tables (dbt_project.yml publish_order):
--   required columns (NOT NULL), allowed values (CHECK), links to other tables (FOREIGN KEY; a parent that is also
--   published is checked against its build table, because publish replaces both together), duplicate keys (PRIMARY KEY).
-- Last line: "== N rule(s) would fail" — 0 means the publish will go through.
\set ON_ERROR_STOP on
SET pgaudit.log = 'none';
DO $$
DECLARE
  tabs text[] := string_to_array('core.facility,core.organization,core.vendor,core.product,core.code_set,core.provider,core.patient,core.patient_identifier,core.encounter,clinical_inpatient.admission,clinical_inpatient.diagnosis,clinical_inpatient.observation,clinical_outpatient.visit,clinical_outpatient.diagnosis,clinical_inpatient.procedure,clinical_inpatient.theatre_booking,clinical_inpatient.discharge_summary,clinical_outpatient.symptom,diagnostics.test_definition,diagnostics.service_request,diagnostics.diagnostic_report,diagnostics.lab_result,diagnostics.document,diagnostics.scanned_document,pharmacy.medication,pharmacy.medication_ingredient,pharmacy.medication_request,pharmacy.medication_dispense,operations.ward,operations.asset,operations.maintenance_work_order,operations.ward_staffing,operations.utility_reading,claims.coverage,claims.claim,claims.claim_line,claims.remittance,claims.premium_payment,claims.preauthorization,claims.benefit_balance,sales.customer,sales.sales_order,sales.order_line,procurement.purchase_order,procurement.po_line,procurement.goods_receipt,procurement.stock_level,finance.invoice,finance.payment,finance.charge_item,finance.gl_entry,finance.budget,governance.consent', ',');
  t text; b text; r record; n bigint; fails int := 0; cols text; pcols text; parent text; sql text;
  bcols text[];
BEGIN
  FOREACH t IN ARRAY tabs LOOP
    b := 'build.' || replace(t, '.', '__');
    IF to_regclass(b) IS NULL THEN RAISE NOTICE 'MISSING  % (no build table: not rebuilt?)', b; fails := fails + 1; CONTINUE; END IF;
    SELECT array_agg(column_name::text) INTO bcols FROM information_schema.columns
     WHERE table_schema = 'build' AND table_name = replace(t, '.', '__');

    -- required columns (a live column the build does not produce counts as all-null unless it has a default)
    FOR r IN SELECT a.attname::text AS col, a.atthasdef AS has_default FROM pg_attribute a
              WHERE a.attrelid = t::regclass AND a.attnum > 0 AND NOT a.attisdropped AND a.attnotnull AND a.attname <> 'loaded_at'
    LOOP
      IF r.col = ANY (bcols) THEN
        EXECUTE format('SELECT count(*) FROM %s WHERE %I IS NULL', b, r.col) INTO n;
      ELSIF NOT r.has_default THEN
        EXECUTE format('SELECT count(*) FROM %s', b) INTO n;
      ELSE n := 0; END IF;
      IF n > 0 THEN fails := fails + 1; RAISE NOTICE 'NOT NULL %.%: % row(s) empty', t, r.col, n; END IF;
    END LOOP;

    -- allowed values (CHECK constraints), evaluated on the build rows
    FOR r IN SELECT conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid = t::regclass AND contype = 'c' LOOP
      BEGIN
        EXECUTE format('SELECT count(*) FROM %s WHERE NOT coalesce((%s), true)', b, regexp_replace(r.def, '^CHECK \((.*)\)$', '\1')) INTO n;
        IF n > 0 THEN fails := fails + 1; RAISE NOTICE 'CHECK    % %: % row(s) — %', t, r.conname, n, r.def; END IF;
      EXCEPTION WHEN undefined_column THEN NULL;  -- the rule names a column the build does not produce
      END;
    END LOOP;

    -- duplicate keys
    SELECT string_agg(quote_ident(a.attname), ',') INTO cols
      FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY (i.indkey)
     WHERE i.indrelid = t::regclass AND i.indisprimary;
    IF cols IS NOT NULL THEN
      EXECUTE format('SELECT count(*) FROM (SELECT 1 FROM %s GROUP BY %s HAVING count(*) > 1) d', b, cols) INTO n;
      IF n > 0 THEN fails := fails + 1; RAISE NOTICE 'PKEY     % (%): % duplicated key(s)', t, cols, n; END IF;
    END IF;

    -- links to other tables
    FOR r IN SELECT c.conname, c.confrelid::regclass::text AS ptab,
                    (SELECT string_agg(quote_ident(attname), ',' ORDER BY k.o) FROM unnest(c.conkey) WITH ORDINALITY k(n, o)
                       JOIN pg_attribute ON attrelid = c.conrelid AND attnum = k.n) AS fk,
                    (SELECT string_agg(quote_ident(attname), ',' ORDER BY k.o) FROM unnest(c.confkey) WITH ORDINALITY k(n, o)
                       JOIN pg_attribute ON attrelid = c.confrelid AND attnum = k.n) AS pk
               FROM pg_constraint c WHERE c.conrelid = t::regclass AND c.contype = 'f'
    LOOP
      parent := CASE WHEN r.ptab = ANY (tabs) THEN 'build.' || replace(r.ptab, '.', '__') ELSE r.ptab END;
      BEGIN
        sql := format('SELECT count(*) FROM %s c WHERE (%s) IS NOT NULL AND NOT EXISTS (SELECT 1 FROM %s p WHERE (%s) = (%s))',
                      b, (SELECT string_agg('c.' || x, ',') FROM unnest(string_to_array(r.fk, ',')) x), parent,
                      (SELECT string_agg('p.' || x, ',') FROM unnest(string_to_array(r.pk, ',')) x),
                      (SELECT string_agg('c.' || x, ',') FROM unnest(string_to_array(r.fk, ',')) x));
        -- a composite key counts only when every part is filled, as Postgres does
        sql := replace(sql, format('(%s) IS NOT NULL', (SELECT string_agg('c.' || x, ',') FROM unnest(string_to_array(r.fk, ',')) x)),
                       (SELECT string_agg('c.' || x || ' IS NOT NULL', ' AND ') FROM unnest(string_to_array(r.fk, ',')) x));
        EXECUTE sql INTO n;
        IF n > 0 THEN fails := fails + 1; RAISE NOTICE 'LINK     %(%) -> %: % row(s) point at nothing', t, r.fk, r.ptab, n; END IF;
      EXCEPTION WHEN undefined_column THEN NULL;
      END;
    END LOOP;
  END LOOP;
  RAISE NOTICE '== % rule(s) would fail', fails;
END $$;
