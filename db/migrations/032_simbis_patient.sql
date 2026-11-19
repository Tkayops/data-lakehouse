-- 032 SIMBIS source, slice 1: patients and their identifiers into the Afya ID register.
--
-- SIMBIS is a hospital information system (MariaDB) brought in as a source (docs/simbis-mapping.md). This first slice
-- lands its patient master and feeds it through the SAME identity resolution the demo EHR uses (mpi.sync, migration
-- 029), so a SIMBIS patient gets one Afya ID across the lakehouse, merged with any matching record. Later slices add
-- visits, labs, pharmacy and billing on top of these Afya IDs.
--
-- Additive: a new staging table and views, a new identifier system, and a generalised mpi.sync() that reads a feed
-- view instead of one hard-coded table. The demo EHR path is unchanged (it is one branch of the same feed).
--
-- DRAFT: not yet run against SIMBIS data. mpi.sync() is identity-critical; test on the server with a small, sealed
-- sample before a full load. Nothing here loads data.

SET ROLE hdw_owner;

-- The feed views below union the demo EHR's change-capture staging tables, which are created at runtime by the
-- JDBC sink (not by a migration) and so may not exist on a fresh deploy. Ensure empty stubs so the views compile;
-- change capture uses and evolves them if the demo pipeline runs, and they stay empty for a SIMBIS-only install.
CREATE TABLE IF NOT EXISTS staging.ehr_patients (
  patient_no text PRIMARY KEY, first_name text, last_name text, national_id text, dob date, gender text,
  phone text, email text, address text, town text, home_facility text, confidentiality text, sensitivity text,
  updated_at timestamptz);
CREATE TABLE IF NOT EXISTS staging.billing_coverages (
  coverage_no text PRIMARY KEY, patient_no text, payer_code text, plan text, member_no text,
  start_date date, end_date date, status text, updated_at timestamptz);
GRANT SELECT, INSERT, UPDATE ON staging.ehr_patients, staging.billing_coverages TO hdw_loader;

-- The hospital number namespace for SIMBIS (distinct from the demo EHR's 'ehr-mrn'; the hash includes the system, so
-- the same code string in both systems is two different identifiers).
INSERT INTO mpi.system (code, uri, label, strong, scope) VALUES
  ('simbis-mrn', 'https://afya.health/id/source/simbis/customercode', 'Hospital patient number (SIMBIS)', true, 'SIMBIS')
ON CONFLICT (code) DO NOTHING;

-- Landing table: the subset of master_customer this slice uses. The loader inserts plain values; the sealing trigger
-- (migration 024) encrypts national_id and member_no on write, exactly as for staging.ehr_patients. Written by the
-- loader, read by dbt and mpi.sync().
CREATE TABLE IF NOT EXISTS staging.simbis_master_customer (
  customercode      text PRIMARY KEY,          -- the patient number (MRN)
  first_name        text NOT NULL DEFAULT '',
  middle_name       text NOT NULL DEFAULT '',
  last_name         text NOT NULL DEFAULT '',
  gender            text NOT NULL DEFAULT '',   -- free text in SIMBIS ('Male'/'Female'/'M'/…); normalised in the view
  dob               date,
  national_id       text,                       -- sealed on write
  phone             text,
  email             text,
  address_line      text,
  town              text,
  marital_status    text,
  blood_group       text,
  payer             text,                       -- insurer/TPA name as SIMBIS records it (tpacompany/insuranceplan)
  member_no         text,                       -- insurance/member number; sealed on write
  registration_date date,
  updated_at        timestamptz NOT NULL DEFAULT now(),   -- from master_customer.dateposted
  landed_at         timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT, UPDATE ON staging.simbis_master_customer TO hdw_loader;
-- national_id and member_no are sealed at landing: registered in governance.sealed_column after RESET ROLE below
-- (that table is superuser-owned), like ehr_patients.national_id / billing_coverages.member_no (024).

-- Normalised patient view: master_customer cast into the same contract as staging.ehr_patients, so the register and
-- the core models read SIMBIS and the demo EHR the same way. national_id stays sealed (passed through).
-- home_facility is a single constant here (SIMBIS is one hospital); map it to real location codes in a later slice.
CREATE OR REPLACE VIEW staging.simbis_patients AS
SELECT customercode AS patient_no,
       national_id,                                   -- sealed
       nullif(trim(first_name), '')  AS first_name,
       nullif(trim(last_name), '')   AS last_name,
       dob,
       CASE lower(left(nullif(trim(gender), ''), 1)) WHEN 'm' THEN 'M' WHEN 'f' THEN 'F'
            WHEN '' THEN '' WHEN NULL THEN '' ELSE 'O' END AS gender,
       nullif(trim(phone), '')        AS phone,
       nullif(trim(email), '')        AS email,
       nullif(trim(address_line), '') AS address,
       nullif(trim(town), '')         AS town,
       'SIMBIS-MAIN'::text            AS home_facility,
       'N'::char(1)                   AS confidentiality,   -- demographics carry no sensitivity label; set by clinical slices
       ''::text                       AS sensitivity,
       updated_at
FROM staging.simbis_master_customer;
GRANT SELECT ON staging.simbis_patients TO hdw_loader, hdw_owner;

-- Cover view: the SHA number (government fund) and insurers' member numbers from the patient master. Provisional:
-- only a payer we can classify yields an identifier; the rest wait for a proper payer crosswalk and the
-- member_insurance / visit-level cover in a later slice.
CREATE OR REPLACE VIEW staging.simbis_cover AS
SELECT customercode AS patient_no,
       CASE WHEN upper(payer) ~ '(SHA|NHIF|SOCIAL HEALTH)' THEN 'sha'
            ELSE 'insurer/SIMBIS-' || upper(regexp_replace(payer, '[^A-Za-z0-9]+', '', 'g')) END AS payer_system,
       member_no                                        -- sealed
FROM staging.simbis_master_customer
WHERE nullif(trim(payer), '') IS NOT NULL AND member_no IS NOT NULL;
GRANT SELECT ON staging.simbis_cover TO hdw_loader, hdw_owner;

-- ---------------------------------------------------------------------------------------------------------------
-- Feed views: every patient source the register resolves, in one shape. Adding a source = adding a UNION branch
-- here, not touching mpi.sync(). `feed_key` is unique across sources; `id_system`/`src` tag where a row comes from.
CREATE OR REPLACE VIEW mpi.patient_feed AS
  SELECT 'ehr'::text AS src, 'ehr-mrn'::text AS id_system, patient_no,
         'ehr-mrn:' || patient_no AS feed_key,
         national_id, first_name, last_name, dob, gender, phone, home_facility, updated_at
    FROM staging.ehr_patients
  UNION ALL
  SELECT 'simbis', 'simbis-mrn', patient_no, 'simbis-mrn:' || patient_no,
         national_id, first_name, last_name, dob, gender, phone, home_facility, updated_at
    FROM staging.simbis_patients;

CREATE OR REPLACE VIEW mpi.cover_feed AS
  SELECT 'ehr-mrn'::text AS id_system, patient_no,
         CASE WHEN payer_code = 'ORG-GOV' THEN 'sha' ELSE 'insurer/' || payer_code END AS payer_system,
         member_no, 'billing'::text AS src
    FROM staging.billing_coverages
  UNION ALL
  SELECT 'simbis-mrn', patient_no, payer_system, member_no, 'simbis'
    FROM staging.simbis_cover;

-- ---------------------------------------------------------------------------------------------------------------
-- mpi.sync(), generalised to read mpi.patient_feed / mpi.cover_feed. The logic, thresholds and review flow are
-- exactly those of migration 029; only the input is widened and the per-source literals ('ehr-mrn', 'ehr') become
-- per-row (feed.id_system, feed.src), and the row key is feed_key (unique across sources) rather than patient_no.
CREATE OR REPLACE FUNCTION mpi.sync() RETURNS jsonb
  LANGUAGE plpgsql
  AS $$
DECLARE
  r record; c record;
  afya text; holder text; best text; best_score numeric; cands jsonb; since timestamptz; upto timestamptz;
  n_new int := 0; n_link int := 0; n_review int := 0; n_known int := 0; n_cover int := 0; n_conflict int := 0;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('mpi.sync'));

  SELECT synced_up_to INTO since FROM mpi.sync_state WHERE id = 1;
  SELECT max(updated_at) INTO upto FROM mpi.patient_feed;
  CREATE TEMP TABLE src ON COMMIT DROP AS
  SELECT p.feed_key, p.src, p.id_system, p.patient_no,
         nullif(trim(governance.reveal(governance.sealed_to_protected(p.national_id))), '') AS national_id,
         p.first_name, p.last_name, p.dob, p.gender, p.phone, p.home_facility,
         mpi.find(p.id_system, p.patient_no) AS afya_id, true AS changed
    FROM mpi.patient_feed p
   WHERE since IS NULL OR p.updated_at > since;
  INSERT INTO src
  SELECT p.feed_key, p.src, p.id_system, p.patient_no,
         nullif(trim(governance.reveal(governance.sealed_to_protected(p.national_id))), ''),
         p.first_name, p.last_name, p.dob, p.gender, p.phone, p.home_facility, mpi.find(p.id_system, p.patient_no), false
    FROM mpi.patient_feed p
   WHERE since IS NOT NULL AND p.updated_at <= since
     AND (p.dob IN (SELECT dob FROM src) OR mpi.normalise(p.phone) IN (SELECT mpi.normalise(phone) FROM src));
  CREATE INDEX ON src (dob);
  ANALYZE src;

  FOR r IN SELECT * FROM src WHERE changed ORDER BY feed_key LOOP
    afya := r.afya_id;
    IF afya IS NOT NULL THEN
      n_known := n_known + 1;
      IF r.national_id IS NOT NULL THEN
        holder := mpi.register(afya, 'national-id', r.national_id, r.src);
        IF holder <> afya THEN
          INSERT INTO mpi.link_decision (kind, afya_id, other_afya_id, system, reason)
          VALUES ('conflict', afya, holder, 'national-id', 'the same national ID on two people: a person decides (merge or correct the source)');
          n_conflict := n_conflict + 1;
        END IF;
      END IF;
      CONTINUE;
    END IF;

    -- 1. A national ID already in the register.
    IF r.national_id IS NOT NULL THEN
      afya := mpi.find('national-id', r.national_id);
      IF afya IS NOT NULL THEN
        PERFORM mpi.register(afya, r.id_system, r.patient_no, r.src, true);
        INSERT INTO mpi.link_decision (kind, afya_id, system, reason) VALUES ('link', afya, 'national-id', 'same national ID');
        n_link := n_link + 1;
        CONTINUE;
      END IF;
    END IF;

    -- 2. A score against people already registered with a similar record (blocked on date of birth or phone).
    best := NULL; best_score := NULL; cands := '[]';
    FOR c IN
      SELECT s.afya_id, mpi.match_score(r.first_name, r.last_name, r.dob, r.gender, r.phone, r.home_facility,
                                        s.first_name, s.last_name, s.dob, s.gender, s.phone, s.home_facility) AS score,
             s.national_id AS their_nid
        FROM src s
       WHERE s.afya_id IS NOT NULL AND s.feed_key <> r.feed_key
         AND (s.dob = r.dob OR (mpi.normalise(s.phone) IS NOT NULL AND mpi.normalise(s.phone) = mpi.normalise(r.phone)))
       ORDER BY 2 DESC LIMIT 5
    LOOP
      IF c.their_nid IS NOT NULL AND r.national_id IS NOT NULL AND mpi.normalise(c.their_nid) <> mpi.normalise(r.national_id) THEN
        CONTINUE;
      END IF;
      cands := cands || jsonb_build_object('afya_id', c.afya_id, 'score', c.score);
      IF best IS NULL THEN best := c.afya_id; best_score := c.score; END IF;
    END LOOP;

    IF best_score >= 11 THEN
      PERFORM mpi.register(best, r.id_system, r.patient_no, r.src);
      IF r.national_id IS NOT NULL THEN PERFORM mpi.register(best, 'national-id', r.national_id, r.src); END IF;
      INSERT INTO mpi.link_decision (kind, afya_id, system, score, reason) VALUES ('link', best, r.id_system, best_score, 'score');
      UPDATE src SET afya_id = best WHERE feed_key = r.feed_key;
      n_link := n_link + 1;
      CONTINUE;
    END IF;

    -- 3. A new person (provisional while a review is open).
    afya := mpi.new_afya_id();
    INSERT INTO mpi.person (afya_id) VALUES (afya);
    PERFORM mpi.register(afya, r.id_system, r.patient_no, r.src, true);
    IF r.national_id IS NOT NULL THEN PERFORM mpi.register(afya, 'national-id', r.national_id, r.src); END IF;
    PERFORM mpi.register(afya, 'legacy', mpi.legacy_patient_id(r.national_id, r.patient_no), 'warehouse');
    UPDATE src SET afya_id = afya WHERE feed_key = r.feed_key;
    IF best_score >= 6 THEN
      INSERT INTO mpi.review_item (source, source_key, afya_id, candidates, reason)
      VALUES (r.src, mpi.identifier_hash(r.id_system, r.patient_no), afya, cands, 'possible match: score ' || best_score);
      INSERT INTO mpi.link_decision (kind, afya_id, other_afya_id, system, score, reason)
      VALUES ('review', afya, best, r.id_system, best_score, 'queued for a person');
      n_review := n_review + 1;
    ELSE
      INSERT INTO mpi.link_decision (kind, afya_id, system, score, reason) VALUES ('new', afya, r.id_system, best_score, 'no match');
      n_new := n_new + 1;
    END IF;
  END LOOP;

  -- Cover: the SHA number and insurers' member numbers, linked through the cover's patient (any source).
  FOR r IN
    SELECT cf.id_system, cf.patient_no, cf.payer_system,
           nullif(trim(governance.reveal(governance.sealed_to_protected(cf.member_no))), '') AS member_no, cf.src
      FROM mpi.cover_feed cf
     WHERE since IS NULL OR cf.patient_no IN (SELECT patient_no FROM src WHERE id_system = cf.id_system)
  LOOP
    afya := mpi.find(r.id_system, r.patient_no);
    CONTINUE WHEN afya IS NULL OR r.member_no IS NULL;
    holder := mpi.register(afya, r.payer_system, r.member_no, r.src);
    IF holder <> afya THEN
      INSERT INTO mpi.link_decision (kind, afya_id, other_afya_id, system, reason)
      VALUES ('conflict', afya, holder, r.payer_system, 'the same member number on two people');
      n_conflict := n_conflict + 1;
    ELSE
      n_cover := n_cover + 1;
    END IF;
  END LOOP;

  UPDATE mpi.sync_state SET synced_up_to = coalesce(upto, synced_up_to), synced_at = now() WHERE id = 1;

  UPDATE serving.risk_assessment ra SET patient_id = mpi.find('legacy', ra.patient_id)
   WHERE NOT mpi.valid_afya_id(ra.patient_id) AND mpi.find('legacy', ra.patient_id) IS NOT NULL;

  RETURN jsonb_build_object('known', n_known, 'linked', n_link, 'new', n_new, 'review', n_review,
                            'cover_identifiers', n_cover, 'conflicts', n_conflict);
END $$;

GRANT SELECT ON mpi.patient_feed, mpi.cover_feed TO hdw_owner;
RESET ROLE;

-- Seal national_id and member_no at landing (governance.sealed_column and install_sealing() are superuser-owned).
INSERT INTO governance.sealed_column (table_schema, table_name, column_name) VALUES
  ('staging', 'simbis_master_customer', 'national_id'),
  ('staging', 'simbis_master_customer', 'member_no')
ON CONFLICT DO NOTHING;
SELECT governance.install_sealing();   -- attaches the hdw_seal trigger to the new table
