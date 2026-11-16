-- 007 Security: grants and row-level security.
-- The Data API connects as hdw_api and sets session context (docs/CONTRACT.md) inside each transaction.
-- Every policy fails closed: a missing setting hides all rows.
SET ROLE hdw_owner;

-- Session-context helpers. Simple SQL functions, so the planner inlines them.
CREATE FUNCTION governance.ctx(setting text) RETURNS text
  LANGUAGE sql STABLE PARALLEL SAFE
  AS $$ SELECT nullif(current_setting(setting, true), '') $$;

CREATE FUNCTION governance.ctx_ok() RETURNS boolean
  LANGUAGE sql STABLE PARALLEL SAFE
  AS $$
    SELECT governance.ctx('app.purpose') IS NOT NULL
       AND governance.ctx('app.facility_ids') IS NOT NULL
       AND governance.ctx('app.payer_org') IS NOT NULL
       AND governance.ctx('app.max_confidentiality') IS NOT NULL
       AND governance.ctx('app.consent_permit_org') IS NOT NULL
       AND governance.ctx('app.break_glass') IS NOT NULL
  $$;

CREATE FUNCTION governance.facility_ok(f text) RETURNS boolean
  LANGUAGE sql STABLE PARALLEL SAFE
  AS $$
    SELECT governance.ctx('app.facility_ids') = '*'
        OR f = ANY (string_to_array(governance.ctx('app.facility_ids'), ','))
  $$;

CREATE FUNCTION governance.payer_ok(p text) RETURNS boolean
  LANGUAGE sql STABLE PARALLEL SAFE
  AS $$ SELECT governance.ctx('app.payer_org') = '*' OR p = governance.ctx('app.payer_org') $$;

CREATE FUNCTION governance.conf_rank(c text) RETURNS integer
  LANGUAGE sql IMMUTABLE PARALLEL SAFE
  AS $$ SELECT CASE c WHEN 'N' THEN 0 WHEN 'R' THEN 1 WHEN 'V' THEN 2 END $$;

CREATE FUNCTION governance.label_ok(conf text, sens text[]) RETURNS boolean
  LANGUAGE sql STABLE PARALLEL SAFE
  AS $$
    SELECT governance.conf_rank(conf) <= governance.conf_rank(governance.ctx('app.max_confidentiality'))
       AND coalesce(sens, '{}') <@ coalesce(string_to_array(governance.ctx('app.sensitivity'), ','), '{}'::text[])
  $$;

CREATE FUNCTION governance.break_glass() RETURNS boolean
  LANGUAGE sql STABLE PARALLEL SAFE
  AS $$ SELECT governance.ctx('app.break_glass') = 'true' AND governance.ctx('app.purpose') = 'ETREAT' $$;

-- Grants -------------------------------------------------------------------------------------------
GRANT USAGE ON SCHEMA core, clinical_inpatient, clinical_outpatient, claims, finance, sales, procurement, mart, governance
  TO hdw_api, hdw_ml;
GRANT SELECT ON ALL TABLES IN SCHEMA core, clinical_inpatient, clinical_outpatient, claims, finance, sales, procurement
  TO hdw_api, hdw_ml;
ALTER DEFAULT PRIVILEGES FOR ROLE hdw_owner IN SCHEMA core, clinical_inpatient, clinical_outpatient, claims, finance, sales, procurement
  GRANT SELECT ON TABLES TO hdw_api, hdw_ml;
GRANT SELECT ON governance.dataset, governance.dataset_column, governance.consent TO hdw_api;

GRANT USAGE ON SCHEMA mart TO hdw_bi;
ALTER DEFAULT PRIVILEGES FOR ROLE hdw_owner IN SCHEMA mart GRANT SELECT ON TABLES TO hdw_bi, hdw_api, hdw_ml;

GRANT USAGE ON SCHEMA audit TO hdw_api, hdw_loader, hdw_auditor;
GRANT SELECT ON audit.audit_event TO hdw_api;
GRANT SELECT, INSERT, UPDATE ON audit.audit_event TO hdw_loader;
GRANT SELECT ON ALL TABLES IN SCHEMA audit TO hdw_auditor;

-- Row-level security -------------------------------------------------------------------------------
-- Consent is written inline (not in a function) so the planner can turn it into an anti-join.
DO $$
DECLARE
  t record;
  consent_tpl constant text := $tpl$
    (governance.break_glass() OR NOT EXISTS (
       SELECT 1 FROM governance.consent c
        WHERE c.patient_id = %1$s AND c.status = 'active' AND c.provision_type = 'deny'
          AND c.period_start <= current_date AND (c.period_end IS NULL OR c.period_end >= current_date)
          AND (cardinality(c.purposes) = 0 OR governance.ctx('app.purpose') = ANY (c.purposes))
          AND (cardinality(c.actors) = 0 OR c.actors && string_to_array(coalesce(governance.ctx('app.actor_ids'), ''), ','))))
    AND (governance.ctx('app.consent_permit_org') = '*' OR EXISTS (
       SELECT 1 FROM governance.consent c
        WHERE c.patient_id = %1$s AND c.status = 'active' AND c.provision_type = 'permit'
          AND c.period_start <= current_date AND (c.period_end IS NULL OR c.period_end >= current_date)
          AND governance.ctx('app.consent_permit_org') = ANY (c.actors)
          AND (cardinality(c.purposes) = 0 OR governance.ctx('app.purpose') = ANY (c.purposes))))
  $tpl$;
  expr text;
BEGIN
  -- Tables that hold patient data directly.
  FOR t IN
    SELECT * FROM (VALUES
      ('core.encounter',                  'patient_id', 'facility_id', NULL,        true),
      ('clinical_inpatient.admission',    'patient_id', 'facility_id', NULL,        true),
      ('clinical_outpatient.visit',       'patient_id', 'facility_id', NULL,        true),
      ('claims.coverage',                 'patient_id', NULL,          'payer_org', false),
      ('claims.claim',                    'patient_id', 'facility_id', 'payer_org', true),
      ('finance.invoice',                 'patient_id', 'facility_id', NULL,        false)
    ) AS v(tbl, patient_col, facility_col, payer_col, labelled)
  LOOP
    expr := 'governance.ctx_ok()';
    IF t.facility_col IS NOT NULL THEN expr := expr || format(' AND governance.facility_ok(%I)', t.facility_col); END IF;
    IF t.payer_col IS NOT NULL THEN expr := expr || format(' AND governance.payer_ok(%I)', t.payer_col); END IF;
    IF t.labelled THEN expr := expr || ' AND governance.label_ok(confidentiality, sensitivity)'; END IF;
    -- Qualify the column with its table: unqualified, it would resolve to governance.consent's own patient_id.
    expr := expr || format(' AND (%1$I IS NULL OR %2$s)', t.patient_col,
                           format(consent_tpl, format('%I.%I', split_part(t.tbl, '.', 2), t.patient_col)));
    EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', t.tbl);
    EXECUTE format('CREATE POLICY api_read ON %s FOR SELECT TO hdw_api USING (%s)', t.tbl, expr);
  END LOOP;

  -- Patients: visible through their home facility or any encounter the caller can see.
  ALTER TABLE core.patient ENABLE ROW LEVEL SECURITY;
  EXECUTE format($p$
    CREATE POLICY api_read ON core.patient FOR SELECT TO hdw_api USING (
      governance.ctx_ok()
      AND governance.label_ok(confidentiality, sensitivity)
      AND (governance.facility_ok(home_facility_id)
           OR EXISTS (SELECT 1 FROM core.encounter e WHERE e.patient_id = patient.patient_id))
      AND %s)
  $p$, format(consent_tpl, 'patient.patient_id'));

  -- Child tables: a row is visible when its parent row is (the parent's own policy applies).
  FOR t IN
    SELECT * FROM (VALUES
      ('core.patient_identifier',         'core.patient',                 'patient_id'),
      ('clinical_inpatient.diagnosis',    'clinical_inpatient.admission', 'encounter_id'),
      ('clinical_inpatient.observation',  'clinical_inpatient.admission', 'encounter_id'),
      ('clinical_outpatient.diagnosis',   'clinical_outpatient.visit',    'encounter_id'),
      ('claims.claim_line',               'claims.claim',                 'claim_id'),
      ('claims.remittance',               'claims.claim',                 'claim_id'),
      ('finance.payment',                 'finance.invoice',              'invoice_id')
    ) AS v(tbl, parent, fk)
  LOOP
    EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', t.tbl);
    EXECUTE format('CREATE POLICY api_read ON %1$s FOR SELECT TO hdw_api USING (EXISTS (SELECT 1 FROM %2$s p WHERE p.%3$I = %4$s.%3$I))',
                   t.tbl, t.parent, t.fk, split_part(t.tbl, '.', 2));
  END LOOP;

  -- The governed lakehouse mirror reads everything; de-identification happens before data scientists see it.
  FOR t IN
    SELECT format('%I.%I', n.nspname, c.relname) AS tbl
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relrowsecurity AND NOT c.relispartition
  LOOP
    EXECUTE format('CREATE POLICY ml_mirror ON %s FOR SELECT TO hdw_ml USING (true)', t.tbl);
  END LOOP;
END $$;
