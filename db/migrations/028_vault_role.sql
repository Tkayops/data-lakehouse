-- 028 Secrets vault (profile vault): the login OpenBao's database secrets engine uses to create short-lived warehouse
-- logins for notebook users (role ml-person: a member of hdw_ml, gone when its lease ends). It may create roles and
-- hand out membership in hdw_ml, but cannot read hdw_ml's data itself (INHERIT FALSE, SET FALSE). Its password is
-- set by scripts/bao.sh, then rotated by OpenBao, so only OpenBao knows it; it is not in .env.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hdw_vault') THEN
    CREATE ROLE hdw_vault NOLOGIN CREATEROLE;
  END IF;
END $$;
ALTER ROLE hdw_vault CREATEROLE;
GRANT hdw_ml TO hdw_vault WITH ADMIN TRUE, INHERIT FALSE, SET FALSE;
GRANT CONNECT ON DATABASE hdw TO hdw_vault;
ALTER ROLE hdw_vault SET pgaudit.log = 'role';

-- A login OpenBao has just created gets hdw_ml's limits and is audited on every read (pgaudit.log needs a superuser
-- to set, so these run as the migration's owner); dropping one ends its sessions first. Both refuse any role that is
-- not an OpenBao login in hdw_ml.
CREATE OR REPLACE FUNCTION governance.configure_ml_login(login text) RETURNS void
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
  AS $$
BEGIN
  IF login NOT LIKE 'v-%' OR NOT pg_has_role(login, 'hdw_ml', 'MEMBER') THEN
    RAISE EXCEPTION 'not an OpenBao workbench login: %', login;
  END IF;
  EXECUTE format('ALTER ROLE %I SET statement_timeout = %L', login, '5min');
  EXECUTE format('ALTER ROLE %I SET idle_in_transaction_session_timeout = %L', login, '10min');
  EXECUTE format('ALTER ROLE %I SET default_transaction_read_only = on', login);
  EXECUTE format('ALTER ROLE %I SET pgaudit.log = %L', login, 'read');
END $$;

CREATE OR REPLACE FUNCTION governance.drop_ml_login(login text) RETURNS void
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
  AS $$
BEGIN
  IF login NOT LIKE 'v-%' THEN
    RAISE EXCEPTION 'not an OpenBao workbench login: %', login;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = login) THEN
    RETURN;
  END IF;
  IF NOT pg_has_role(login, 'hdw_ml', 'MEMBER') THEN
    RAISE EXCEPTION 'not an OpenBao workbench login: %', login;
  END IF;
  PERFORM pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = login;
  EXECUTE format('DROP ROLE %I', login);
END $$;

REVOKE ALL ON FUNCTION governance.configure_ml_login(text), governance.drop_ml_login(text) FROM PUBLIC;
GRANT USAGE ON SCHEMA governance TO hdw_vault;
GRANT EXECUTE ON FUNCTION governance.configure_ml_login(text), governance.drop_ml_login(text) TO hdw_vault;
