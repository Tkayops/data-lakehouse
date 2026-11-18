-- 022 Column encryption for national IDs (pgcrypto). The national ID (core.patient.national_id) and the insurance
-- member number (claims.coverage.member_number) are stored encrypted, so a database dump, a backup, a replica or
-- anyone browsing the tables sees only ciphertext.
--
-- The key is never stored in the database. It is HDW_COLUMN_KEY in .env, and only the logins that need the plain
-- value receive it, as the session setting hdw.column_key in the connection's startup options (PGOPTIONS for dbt,
-- the migrations and the FHIR validation; asyncpg's server_settings for the Data API), so it never appears in a
-- statement and so never in the pgAudit log. A session without the key reads NULL from governance.reveal().
--
-- Encryption is deterministic (AES-256-CBC with a synthetic IV: the first 16 bytes of an HMAC of the value), so the
-- same value always gives the same ciphertext: publishing only rewrites rows that really changed, equal values can
-- still be matched, and governance.reveal() checks the HMAC, so a wrong key fails loudly instead of returning noise.
-- The cost is that equal values are visible as equal; nothing else about the value is.
-- Format: 0x01 (version) || IV (16 bytes) || ciphertext.
--
-- Changing the key: set the new HDW_COLUMN_KEY, restart the API and run dbt (the next publish rewrites every row).

CREATE OR REPLACE FUNCTION governance.column_subkey(purpose text, required boolean) RETURNS bytea
  LANGUAGE plpgsql STABLE
  AS $$
DECLARE k text := current_setting('hdw.column_key', true);
BEGIN
  IF coalesce(k, '') = '' THEN
    IF required THEN
      RAISE EXCEPTION 'hdw.column_key is not set for this session'
        USING HINT = 'Connect with PGOPTIONS=''-c hdw.column_key=...'' (HDW_COLUMN_KEY in .env).';
    END IF;
    RETURN NULL;
  END IF;
  RETURN hmac(purpose, k, 'sha256');
END $$;

CREATE OR REPLACE FUNCTION governance.protect(v text) RETURNS bytea
  LANGUAGE plpgsql STABLE STRICT
  AS $$
DECLARE
  p  bytea := convert_to(v, 'UTF8');
  iv bytea := substr(hmac(p, governance.column_subkey('mac', true), 'sha256'), 1, 16);
BEGIN
  RETURN '\x01'::bytea || iv || encrypt_iv(p, governance.column_subkey('enc', true), iv, 'aes-cbc/pad:pkcs');
END $$;

CREATE OR REPLACE FUNCTION governance.reveal(c bytea) RETURNS text
  LANGUAGE plpgsql STABLE STRICT
  AS $$
DECLARE
  enc bytea := governance.column_subkey('enc', false);
  p   bytea;
BEGIN
  IF enc IS NULL THEN
    RETURN NULL;  -- no key in this session: the value stays hidden
  END IF;
  IF get_byte(c, 0) <> 1 THEN
    RAISE EXCEPTION 'unknown column encryption version %', get_byte(c, 0);
  END IF;
  BEGIN
    p := decrypt_iv(substr(c, 18), enc, substr(c, 2, 16), 'aes-cbc/pad:pkcs');
  EXCEPTION WHEN OTHERS THEN
    p := NULL;
  END;
  IF p IS NULL OR substr(hmac(p, governance.column_subkey('mac', true), 'sha256'), 1, 16) <> substr(c, 2, 16) THEN
    RAISE EXCEPTION 'cannot decrypt: hdw.column_key is not the key this value was encrypted with';
  END IF;
  RETURN convert_from(p, 'UTF8');
END $$;

REVOKE ALL ON FUNCTION governance.column_subkey(text, boolean), governance.protect(text), governance.reveal(bytea) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION governance.column_subkey(text, boolean), governance.protect(text), governance.reveal(bytea)
  TO hdw_owner, hdw_api;

-- Encrypt what is there now (this session has the key: migrate.sh connects with it): the live tables and the patient
-- history kept by the dbt snapshot (history.patient_history, if dbt has run). The staging copies written by change
-- capture (staging.ehr_patients, staging.billing_coverages) and the raw archive stay as the source sends them.
DO $$
DECLARE c record;
BEGIN
  FOR c IN SELECT table_schema, table_name, column_name FROM information_schema.columns
            WHERE (table_schema, table_name, column_name) IN (('core', 'patient', 'national_id'),
                   ('claims', 'coverage', 'member_number'), ('history', 'patient_history', 'national_id'))
              AND data_type = 'text'
  LOOP
    EXECUTE format('ALTER TABLE %I.%I ALTER COLUMN %I TYPE bytea USING governance.protect(%I)',
                   c.table_schema, c.table_name, c.column_name, c.column_name);
  END LOOP;
END $$;
COMMENT ON COLUMN core.patient.national_id IS 'Encrypted (migration 022): governance.reveal(national_id) with hdw.column_key set';
COMMENT ON COLUMN claims.coverage.member_number IS 'Encrypted (migration 022): governance.reveal(member_number) with hdw.column_key set';

SELECT governance.refresh_catalog();
