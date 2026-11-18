-- 024 National IDs sealed from the moment they land: in the change-capture staging tables and the raw archive.
--
-- Staging is written by the Kafka Connect sink, which logs every connection setting, so it must never hold the
-- column key (022). These values are therefore sealed with a public key: anyone may seal, only the holder of
-- HDW_COLUMN_KEY can open. The key pair is made once by migrate.sh (RSA 3072, OpenPGP); its private half is stored
-- here encrypted with HDW_COLUMN_KEY (governance.protect, 022), so the database alone cannot open anything. (Not an
-- OpenPGP passphrase: pgcrypto re-derives that for every value, about 30 times slower.)
--
--   governance.seal(text) -> 'sealed1:<base64>'          a trigger seals the listed staging columns on every write;
--                                                         the archiver seals the same fields in the raw archive
--   governance.sealed_to_protected(text) -> bytea       for dbt: the value in the deterministic form of 022, opened
--                                                         once and cached (governance.sealed_cache), because opening
--                                                         an RSA-sealed value costs about a millisecond
--
-- Sealing is randomised, so the same value seals differently each time; a row's sealed value changes only when
-- the row is written again. Kafka still carries the values for its retention period (on the encrypted disk, 5.2).

CREATE TABLE IF NOT EXISTS governance.column_keypair (
  id          integer PRIMARY KEY CHECK (id = 1),
  public_key  text NOT NULL,      -- ASCII-armoured OpenPGP public key: anyone may read it
  private_key bytea NOT NULL,     -- ASCII-armoured OpenPGP private key, encrypted with governance.protect()
  created_at  timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON governance.column_keypair FROM PUBLIC;
GRANT SELECT (id, public_key) ON governance.column_keypair TO PUBLIC;
GRANT SELECT ON governance.column_keypair TO hdw_owner;

-- Which landing columns are sealed.
CREATE TABLE IF NOT EXISTS governance.sealed_column (
  table_schema text NOT NULL,
  table_name   text NOT NULL,
  column_name  text NOT NULL,
  PRIMARY KEY (table_schema, table_name, column_name)
);
INSERT INTO governance.sealed_column VALUES ('staging', 'ehr_patients', 'national_id'), ('staging', 'billing_coverages', 'member_no')
ON CONFLICT DO NOTHING;
GRANT SELECT ON governance.sealed_column TO PUBLIC;

-- sealed value (by its SHA-256) -> the same value in 022's deterministic form. Holds no plain value.
CREATE TABLE IF NOT EXISTS governance.sealed_cache (
  sealed_hash bytea PRIMARY KEY,
  protected   bytea NOT NULL,
  cached_at   timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON governance.sealed_cache FROM PUBLIC;
GRANT SELECT, INSERT, DELETE ON governance.sealed_cache TO hdw_owner;

CREATE OR REPLACE FUNCTION governance.seal(v text) RETURNS text
  LANGUAGE plpgsql VOLATILE STRICT
  SET search_path = pg_catalog, public
  AS $$
DECLARE pub text;
BEGIN
  IF v LIKE 'sealed1:%' THEN
    RETURN v;  -- already sealed
  END IF;
  SELECT public_key INTO pub FROM governance.column_keypair WHERE id = 1;
  IF pub IS NULL THEN
    RAISE EXCEPTION 'no column key pair yet: run the migrations (migrate.sh makes it)';
  END IF;
  RETURN 'sealed1:' || translate(encode(pgp_pub_encrypt(v, dearmor(pub), 'cipher-algo=aes256, compress-algo=0'), 'base64'), E'\n', '');
END $$;

CREATE OR REPLACE FUNCTION governance.sealed_to_protected(v text) RETURNS bytea
  LANGUAGE plpgsql VOLATILE STRICT
  AS $$
DECLARE
  h bytea;
  p bytea;
  priv text;  -- the opened private key, in this function's memory only
BEGIN
  IF v NOT LIKE 'sealed1:%' THEN
    RETURN governance.protect(v);  -- not sealed (landed before 024, or a source without sealing)
  END IF;
  h := digest(v, 'sha256');
  SELECT protected INTO p FROM governance.sealed_cache WHERE sealed_hash = h;
  IF p IS NULL THEN
    BEGIN
      SELECT governance.reveal(private_key) INTO priv FROM governance.column_keypair WHERE id = 1;
      p := governance.protect(pgp_pub_decrypt(decode(substr(v, 9), 'base64'), dearmor(priv)));
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'cannot open a sealed value: %', SQLERRM
        USING HINT = 'The session needs hdw.column_key (HDW_COLUMN_KEY), which unlocks the column key pair.';
    END;
    INSERT INTO governance.sealed_cache (sealed_hash, protected) VALUES (h, p) ON CONFLICT DO NOTHING;
  END IF;
  RETURN p;
END $$;

REVOKE ALL ON FUNCTION governance.seal(text), governance.sealed_to_protected(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION governance.seal(text) TO hdw_loader, hdw_archiver, hdw_owner;
GRANT EXECUTE ON FUNCTION governance.sealed_to_protected(text) TO hdw_owner;

-- Trigger: seals the listed columns of the row being written.
CREATE OR REPLACE FUNCTION governance.seal_row() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
DECLARE c text; changes jsonb := '{}';
BEGIN
  FOR c IN SELECT column_name FROM governance.sealed_column WHERE table_schema = TG_TABLE_SCHEMA AND table_name = TG_TABLE_NAME LOOP
    IF to_jsonb(NEW) ->> c IS NOT NULL AND to_jsonb(NEW) ->> c NOT LIKE 'sealed1:%' THEN
      changes := changes || jsonb_build_object(c, governance.seal(to_jsonb(NEW) ->> c));
    END IF;
  END LOOP;
  IF changes <> '{}' THEN
    NEW := jsonb_populate_record(NEW, changes);
  END IF;
  RETURN NEW;
END $$;

-- Puts the trigger on every listed table that exists, and seals what those tables already hold. Run by migrate.sh
-- once the key pair exists, and by the event trigger below when the sink creates a listed table.
CREATE OR REPLACE FUNCTION governance.install_sealing() RETURNS integer
  LANGUAGE plpgsql
  AS $$
DECLARE t record; n integer; total integer := 0;
BEGIN
  FOR t IN SELECT DISTINCT s.table_schema, s.table_name FROM governance.sealed_column s
            WHERE to_regclass(format('%I.%I', s.table_schema, s.table_name)) IS NOT NULL LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'hdw_seal'
                    AND tgrelid = format('%I.%I', t.table_schema, t.table_name)::regclass) THEN
      EXECUTE format('CREATE TRIGGER hdw_seal BEFORE INSERT OR UPDATE ON %I.%I FOR EACH ROW EXECUTE FUNCTION governance.seal_row()',
                     t.table_schema, t.table_name);
    END IF;
    EXECUTE (SELECT format('UPDATE %I.%I SET %s WHERE %s', t.table_schema, t.table_name,
                           string_agg(format('%1$I = governance.seal(%1$I)', column_name), ', '),
                           string_agg(format('(%1$I IS NOT NULL AND %1$I NOT LIKE ''sealed1:%%'')', column_name), ' OR '))
               FROM governance.sealed_column WHERE table_schema = t.table_schema AND table_name = t.table_name);
    GET DIAGNOSTICS n = ROW_COUNT;
    total := total + n;
  END LOOP;
  RETURN total;
END $$;

CREATE OR REPLACE FUNCTION governance.seal_new_table() RETURNS event_trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_event_trigger_ddl_commands() d
              JOIN pg_class c ON c.oid = d.objid JOIN pg_namespace n ON n.oid = c.relnamespace
              JOIN governance.sealed_column s ON s.table_schema = n.nspname AND s.table_name = c.relname
             WHERE d.command_tag = 'CREATE TABLE') THEN
    PERFORM governance.install_sealing();
  END IF;
END $$;

-- The sink's login (hdw_loader) has no access to the governance schema: the trigger runs with its owner's rights
-- (hdw_owner, which may read the public key and the column list), and the event trigger as the migrations' superuser,
-- because creating a trigger needs the table's owner. Neither takes input beyond the row being written.
ALTER FUNCTION governance.seal_row() OWNER TO hdw_owner;
ALTER FUNCTION governance.seal_row() SECURITY DEFINER SET search_path = pg_catalog, public;
ALTER FUNCTION governance.seal_new_table() SECURITY DEFINER SET search_path = pg_catalog, public;
REVOKE ALL ON FUNCTION governance.seal_row(), governance.seal_new_table(), governance.install_sealing() FROM PUBLIC;

DROP EVENT TRIGGER IF EXISTS hdw_seal_new_table;
CREATE EVENT TRIGGER hdw_seal_new_table ON ddl_command_end WHEN TAG IN ('CREATE TABLE')
  EXECUTE FUNCTION governance.seal_new_table();

-- Daily (DAG hdw_retention_daily): drops cache entries whose sealed value is no longer in any listed table, so the
-- cache holds only what staging holds.
CREATE OR REPLACE FUNCTION governance.prune_sealed_cache() RETURNS bigint
  LANGUAGE plpgsql
  AS $$
DECLARE live text; n bigint;
BEGIN
  SELECT string_agg(format('SELECT digest(%I, ''sha256'') AS h FROM %I.%I WHERE %I IS NOT NULL',
                           column_name, table_schema, table_name, column_name), ' UNION ALL ')
    INTO live FROM governance.sealed_column
   WHERE to_regclass(format('%I.%I', table_schema, table_name)) IS NOT NULL;
  EXECUTE format('DELETE FROM governance.sealed_cache c WHERE c.cached_at < now() - interval ''1 day''
                    AND NOT EXISTS (SELECT 1 FROM (%s) l WHERE l.h = c.sealed_hash)', coalesce(live, 'SELECT NULL::bytea AS h'));
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;
ALTER FUNCTION governance.prune_sealed_cache() OWNER TO hdw_owner;
REVOKE ALL ON FUNCTION governance.prune_sealed_cache() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION governance.prune_sealed_cache() TO hdw_owner;
