-- 031 Sources that cannot do change capture land through Apache NiFi (pipeline/nifi). The first is the demo's old bed
-- board (legacy.bed_status in the source database): NiFi polls it every minute for rows whose updated_at moved, and
-- reloads it whole every night, upserting into the landing table below and publishing each row to Kafka topic
-- nifi.legacy.bed_status, which the archiver keeps in the raw archive like the change-capture topics.
-- NiFi signs in as hdw_nifi, which may write this one table and nothing else.

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hdw_nifi') THEN
    CREATE ROLE hdw_nifi NOLOGIN;   -- migrate.sh sets its password from HDW_NIFI_PASSWORD
  END IF;
END $$;
ALTER ROLE hdw_nifi SET pgaudit.log = 'none';
GRANT CONNECT ON DATABASE hdw TO hdw_nifi;

SET ROLE hdw_owner;

CREATE TABLE IF NOT EXISTS staging.legacy_bed_status (
  bed_id        text PRIMARY KEY,
  facility_code text NOT NULL,
  ward          text NOT NULL,
  status        text NOT NULL,
  patient_no    text,
  updated_at    timestamptz NOT NULL,          -- as the bed board recorded it
  landed_at     timestamptz NOT NULL DEFAULT now()   -- when NiFi last wrote the row (set by the trigger below)
);
GRANT USAGE ON SCHEMA staging TO hdw_nifi;
GRANT SELECT, INSERT, UPDATE ON staging.legacy_bed_status TO hdw_nifi;

-- landed_at moves on every upsert, so "nothing landed for a day" means the flow has stopped: the nightly full read
-- lands every row at least once a day.
CREATE OR REPLACE FUNCTION staging.touch_landed_at() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.landed_at := now(); RETURN NEW; END $$;
DROP TRIGGER IF EXISTS legacy_bed_status_landed ON staging.legacy_bed_status;
CREATE TRIGGER legacy_bed_status_landed BEFORE INSERT OR UPDATE ON staging.legacy_bed_status
  FOR EACH ROW EXECUTE FUNCTION staging.touch_landed_at();

-- For monitoring (alert NiFiLandingStale): seconds since NiFi last landed anything; null before its first landing.
CREATE OR REPLACE FUNCTION audit.nifi_landing_age()
  RETURNS TABLE (source text, age_seconds float8)
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
  AS $$ SELECT 'legacy.bed_status', extract(epoch FROM now() - max(landed_at))::float8 FROM staging.legacy_bed_status $$;
REVOKE EXECUTE ON FUNCTION audit.nifi_landing_age() FROM PUBLIC;
RESET ROLE;
GRANT EXECUTE ON FUNCTION audit.nifi_landing_age() TO hdw_monitor;
