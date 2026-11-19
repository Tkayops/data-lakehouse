-- 029 Afya ID: one identifier per person across the lakehouse, and the register of every identifier they are known by
-- (master patient index, schema mpi). Design: the doc "Afya ID: one patient identifier across the Data Lakehouse".
--
--   Afya ID       AFY-XXXX-XXXX-XXC: 10 random Crockford base-32 characters + a Luhn mod 32 check character. Random,
--                 issued once, never derived from the person, never reused (a merged ID points at its survivor).
--   mpi.person    one row per Afya ID
--   mpi.identifier every identifier a person is known by: (system, value), stored as a keyed hash for lookup and
--                 encrypted (governance.protect) for those allowed to see it; never in plain
--   mpi.sync()    run by dbt before every build (on-run-start): links each source record to an Afya ID, by an
--                 identifier already in the register, then by national ID, then by a score on name, date of birth,
--                 sex, phone and home facility; issues new IDs; queues uncertain matches for a person
--
-- The hash key is derived from HDW_COLUMN_KEY (governance.column_subkey 'mpi'), so it is never in the database; dbt and
-- the Data API have it. Changing HDW_COLUMN_KEY means re-hashing the register (mpi.rehash, not built yet).

CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS fuzzystrmatch;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'mpi') THEN
    CREATE SCHEMA mpi AUTHORIZATION hdw_owner;
  END IF;
END $$;

SET ROLE hdw_owner;

-- Identifier systems. The base is a placeholder until the domain is agreed.
CREATE TABLE mpi.system (
  code        text PRIMARY KEY,           -- short name used in the API and the audit trail
  uri         text NOT NULL UNIQUE,       -- FHIR Identifier.system
  label       text NOT NULL,
  strong      boolean NOT NULL,           -- unique to one person: a match on it links at once
  scope       text NOT NULL               -- what it is unique within
);
INSERT INTO mpi.system VALUES
  ('afya',         'https://afya.health/id/afya',               'Afya ID',                    true,  'everyone'),
  ('national-id',  'https://afya.health/id/national-id',        'National ID',                true,  'Kenya'),
  ('sha',          'https://afya.health/id/sha',                'SHA number',                 true,  'SHA members'),
  ('ehr-mrn',      'https://afya.health/id/source/ehr/patient-no', 'Hospital patient number (EHR)', true, 'the EHR'),
  ('legacy',       'https://afya.health/id/legacy-patient-id',  'Earlier warehouse patient ID', true, 'this warehouse'),
  ('passport',     'https://afya.health/id/passport',           'Passport number',            true,  'one country'),
  ('birth-cert',   'https://afya.health/id/birth-cert',         'Birth certificate number',   true,  'Kenya');
-- Insurers: one system per payer, https://afya.health/id/insurer/<org id> (codes insurer/ORG-PAYA, …), added by sync.

CREATE OR REPLACE FUNCTION mpi.check_char(body text) RETURNS text
  LANGUAGE plpgsql IMMUTABLE STRICT
  AS $$
-- Luhn mod 32 over the Crockford alphabet: catches any single wrong character and most swaps of two neighbours.
DECLARE
  alphabet constant text := '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  factor int := 2; total int := 0; addend int; i int;
BEGIN
  FOR i IN REVERSE length(body)..1 LOOP
    addend := factor * (strpos(alphabet, substr(body, i, 1)) - 1);
    factor := CASE factor WHEN 2 THEN 1 ELSE 2 END;
    total := total + addend / 32 + addend % 32;
  END LOOP;
  RETURN substr(alphabet, (32 - total % 32) % 32 + 1, 1);
END $$;

CREATE OR REPLACE FUNCTION mpi.valid_afya_id(id text) RETURNS boolean
  LANGUAGE sql IMMUTABLE STRICT
  AS $$
    SELECT id ~ '^AFY-[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{3}$'
       AND mpi.check_char(substr(replace(substr(id, 5), '-', ''), 1, 10)) = right(id, 1)
  $$;

CREATE OR REPLACE FUNCTION mpi.new_afya_id() RETURNS text
  LANGUAGE plpgsql VOLATILE
  AS $$
DECLARE
  alphabet constant text := '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  raw bytea := gen_random_bytes(10);
  body text := '';
  i int;
BEGIN
  FOR i IN 0..9 LOOP
    body := body || substr(alphabet, get_byte(raw, i) % 32 + 1, 1);   -- 256 is a multiple of 32: no bias
  END LOOP;
  body := body || mpi.check_char(body);
  RETURN 'AFY-' || substr(body, 1, 4) || '-' || substr(body, 5, 4) || '-' || substr(body, 9, 3);
END $$;

-- Values are compared after normalising: no spaces, dashes, dots or slashes, upper case.
CREATE OR REPLACE FUNCTION mpi.normalise(value text) RETURNS text
  LANGUAGE sql IMMUTABLE STRICT
  AS $$ SELECT nullif(upper(regexp_replace(value, '[[:space:]./-]', '', 'g')), '') $$;

CREATE OR REPLACE FUNCTION mpi.identifier_hash(system text, value text) RETURNS bytea
  LANGUAGE sql STABLE STRICT
  AS $$ SELECT hmac(convert_to(system || '|' || mpi.normalise(value), 'UTF8'), governance.column_subkey('mpi', true), 'sha256') $$;

CREATE TABLE mpi.person (
  afya_id     text PRIMARY KEY CHECK (mpi.valid_afya_id(afya_id)),
  status      text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'merged')),
  merged_into text REFERENCES mpi.person,
  created_at  timestamptz NOT NULL DEFAULT now(),
  created_by  text NOT NULL DEFAULT current_user
);

CREATE TABLE mpi.identifier (
  id              bigserial PRIMARY KEY,
  afya_id         text NOT NULL REFERENCES mpi.person,
  system          text NOT NULL,             -- mpi.system.code, or insurer/<org id>
  value_hash      bytea NOT NULL,
  value_protected bytea,                     -- governance.protect(value): readable only with the column key
  source          text NOT NULL,             -- where it was seen: ehr, billing, a reviewer
  verified        boolean NOT NULL DEFAULT false,
  first_seen      timestamptz NOT NULL DEFAULT now(),
  last_seen       timestamptz NOT NULL DEFAULT now(),
  active          boolean NOT NULL DEFAULT true
);
CREATE UNIQUE INDEX identifier_one_person ON mpi.identifier (system, value_hash) WHERE active;
CREATE INDEX identifier_by_person ON mpi.identifier (afya_id);

-- How far mpi.sync() has read staging (source updated_at), so each build looks only at what changed.
CREATE TABLE mpi.sync_state (
  id           integer PRIMARY KEY CHECK (id = 1),
  synced_up_to timestamptz,
  synced_at    timestamptz
);
INSERT INTO mpi.sync_state VALUES (1, NULL, NULL);

CREATE TABLE mpi.link_decision (
  id            bigserial PRIMARY KEY,
  decided_at    timestamptz NOT NULL DEFAULT now(),
  kind          text NOT NULL CHECK (kind IN ('new', 'link', 'review', 'merge', 'split', 'conflict')),
  afya_id       text,
  other_afya_id text,
  system        text,
  score         numeric,
  reason        text NOT NULL,
  decided_by    text NOT NULL DEFAULT current_user
);

CREATE TABLE mpi.review_item (
  id          bigserial PRIMARY KEY,
  created_at  timestamptz NOT NULL DEFAULT now(),
  source      text NOT NULL,
  source_key  bytea NOT NULL,                -- the source record's identifier hash
  afya_id     text NOT NULL REFERENCES mpi.person,   -- the provisional Afya ID it was published under
  candidates  jsonb NOT NULL,                -- [{"afya_id": …, "score": …, "agrees": […]}]
  reason      text NOT NULL,
  status      text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'linked', 'kept_separate')),
  decided_by  text,
  decided_at  timestamptz
);

-- Registers an identifier for a person. Returns the Afya ID it now belongs to, or, when another person already holds
-- it, that person's Afya ID (the caller decides what a conflict means).
CREATE OR REPLACE FUNCTION mpi.register(person text, sys text, value text, src text, is_verified boolean DEFAULT false)
  RETURNS text
  LANGUAGE plpgsql
  AS $$
DECLARE h bytea; holder text;
BEGIN
  IF mpi.normalise(value) IS NULL THEN
    RETURN person;
  END IF;
  h := mpi.identifier_hash(sys, value);
  SELECT afya_id INTO holder FROM mpi.identifier WHERE system = sys AND value_hash = h AND active;
  IF holder IS NULL THEN
    INSERT INTO mpi.identifier (afya_id, system, value_hash, value_protected, source, verified)
    VALUES (person, sys, h, governance.protect(value), src, is_verified);
    RETURN person;
  END IF;
  UPDATE mpi.identifier SET last_seen = now() WHERE system = sys AND value_hash = h AND active;
  RETURN holder;
END $$;

CREATE OR REPLACE FUNCTION mpi.find(sys text, value text) RETURNS text
  LANGUAGE sql STABLE STRICT
  AS $$
    SELECT coalesce(p.merged_into, p.afya_id)
      FROM mpi.identifier i JOIN mpi.person p USING (afya_id)
     WHERE i.system = sys AND i.value_hash = mpi.identifier_hash(sys, value) AND i.active
  $$;

-- The legacy warehouse patient ID (before the Afya ID), kept as an identifier so old references still resolve.
CREATE OR REPLACE FUNCTION mpi.legacy_patient_id(national_id text, patient_no text) RETURNS text
  LANGUAGE sql IMMUTABLE
  AS $$ SELECT 'P' || substr(md5(coalesce(nullif(trim(national_id), ''), 'ehr:' || patient_no)), 1, 12) $$;

-- Score of how alike two patient records are (Fellegi-Sunter style weights: agreement adds, disagreement subtracts).
-- Thresholds: 11 and over links automatically, 6 to 11 goes to a person, under 6 is a new person.
CREATE OR REPLACE FUNCTION mpi.match_score(a_given text, a_family text, a_dob date, a_sex text, a_phone text, a_facility text,
                                           b_given text, b_family text, b_dob date, b_sex text, b_phone text, b_facility text)
  RETURNS numeric
  LANGUAGE sql IMMUTABLE
  AS $$
    SELECT (CASE WHEN a_dob = b_dob THEN 4 WHEN abs(a_dob - b_dob) <= 366 THEN 0 ELSE -8 END)
         + (CASE WHEN similarity(lower(a_family), lower(b_family)) >= 0.75
                   OR dmetaphone(a_family) = dmetaphone(b_family) THEN 4 ELSE -3 END)
         + (CASE WHEN similarity(lower(a_given), lower(b_given)) >= 0.75
                   OR dmetaphone(a_given) = dmetaphone(b_given) THEN 3 ELSE -2 END)
         + (CASE WHEN a_sex = b_sex THEN 1 ELSE -8 END)
         + (CASE WHEN mpi.normalise(a_phone) IS NULL OR mpi.normalise(b_phone) IS NULL THEN 0
                 WHEN mpi.normalise(a_phone) = mpi.normalise(b_phone) THEN 4 ELSE -1 END)
         + (CASE WHEN a_facility = b_facility THEN 1 ELSE 0 END)
  $$;

-- Brings the register up to date with staging. Run by dbt's on-run-start hook (as hdw_owner, with the column key).
CREATE OR REPLACE FUNCTION mpi.sync() RETURNS jsonb
  LANGUAGE plpgsql
  AS $$
DECLARE
  r record; c record;
  afya text; holder text; best text; best_score numeric; cands jsonb; since timestamptz; upto timestamptz;
  n_new int := 0; n_link int := 0; n_review int := 0; n_known int := 0; n_cover int := 0; n_conflict int := 0;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('mpi.sync'));

  -- Patients changed since the last sync (all of them the first time), opened once (the national ID lands sealed),
  -- plus every already-linked record that could be a match for them (same date of birth or phone).
  SELECT synced_up_to INTO since FROM mpi.sync_state WHERE id = 1;
  SELECT max(updated_at) INTO upto FROM staging.ehr_patients;
  CREATE TEMP TABLE src ON COMMIT DROP AS
  SELECT p.patient_no, nullif(trim(governance.reveal(governance.sealed_to_protected(p.national_id))), '') AS national_id,
         p.first_name, p.last_name, p.dob, p.gender, p.phone, p.home_facility,
         mpi.find('ehr-mrn', p.patient_no) AS afya_id, true AS changed
    FROM staging.ehr_patients p
   WHERE since IS NULL OR p.updated_at > since;
  INSERT INTO src
  SELECT p.patient_no, nullif(trim(governance.reveal(governance.sealed_to_protected(p.national_id))), ''),
         p.first_name, p.last_name, p.dob, p.gender, p.phone, p.home_facility, mpi.find('ehr-mrn', p.patient_no), false
    FROM staging.ehr_patients p
   WHERE since IS NOT NULL AND p.updated_at <= since
     AND (p.dob IN (SELECT dob FROM src) OR mpi.normalise(p.phone) IN (SELECT mpi.normalise(phone) FROM src));
  CREATE INDEX ON src (dob);
  ANALYZE src;

  FOR r IN SELECT * FROM src WHERE changed ORDER BY patient_no LOOP
    afya := r.afya_id;
    IF afya IS NOT NULL THEN
      n_known := n_known + 1;
      -- A national ID added since: register it, or flag it when another person holds it.
      IF r.national_id IS NOT NULL THEN
        holder := mpi.register(afya, 'national-id', r.national_id, 'ehr');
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
        PERFORM mpi.register(afya, 'ehr-mrn', r.patient_no, 'ehr', true);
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
       WHERE s.afya_id IS NOT NULL AND s.patient_no <> r.patient_no
         AND (s.dob = r.dob OR (mpi.normalise(s.phone) IS NOT NULL AND mpi.normalise(s.phone) = mpi.normalise(r.phone)))
       ORDER BY 2 DESC LIMIT 5
    LOOP
      -- Two different national IDs never link automatically.
      IF c.their_nid IS NOT NULL AND r.national_id IS NOT NULL AND mpi.normalise(c.their_nid) <> mpi.normalise(r.national_id) THEN
        CONTINUE;
      END IF;
      cands := cands || jsonb_build_object('afya_id', c.afya_id, 'score', c.score);
      IF best IS NULL THEN best := c.afya_id; best_score := c.score; END IF;
    END LOOP;

    IF best_score >= 11 THEN
      PERFORM mpi.register(best, 'ehr-mrn', r.patient_no, 'ehr');
      IF r.national_id IS NOT NULL THEN PERFORM mpi.register(best, 'national-id', r.national_id, 'ehr'); END IF;
      INSERT INTO mpi.link_decision (kind, afya_id, system, score, reason) VALUES ('link', best, 'ehr-mrn', best_score, 'score');
      UPDATE src SET afya_id = best WHERE patient_no = r.patient_no;
      n_link := n_link + 1;
      CONTINUE;
    END IF;

    -- 3. A new person (provisional while a review is open).
    afya := mpi.new_afya_id();
    INSERT INTO mpi.person (afya_id) VALUES (afya);
    PERFORM mpi.register(afya, 'ehr-mrn', r.patient_no, 'ehr', true);
    IF r.national_id IS NOT NULL THEN PERFORM mpi.register(afya, 'national-id', r.national_id, 'ehr'); END IF;
    PERFORM mpi.register(afya, 'legacy', mpi.legacy_patient_id(r.national_id, r.patient_no), 'warehouse');
    UPDATE src SET afya_id = afya WHERE patient_no = r.patient_no;
    IF best_score >= 6 THEN
      INSERT INTO mpi.review_item (source, source_key, afya_id, candidates, reason)
      VALUES ('ehr', mpi.identifier_hash('ehr-mrn', r.patient_no), afya, cands, 'possible match: score ' || best_score);
      INSERT INTO mpi.link_decision (kind, afya_id, other_afya_id, system, score, reason)
      VALUES ('review', afya, best, 'ehr-mrn', best_score, 'queued for a person');
      n_review := n_review + 1;
    ELSE
      INSERT INTO mpi.link_decision (kind, afya_id, system, score, reason) VALUES ('new', afya, 'ehr-mrn', best_score, 'no match');
      n_new := n_new + 1;
    END IF;
  END LOOP;

  -- Cover: the SHA number (the government fund) and insurers' member numbers, linked through the cover's patient.
  FOR r IN
    SELECT cv.payer_code, cv.patient_no, nullif(trim(governance.reveal(governance.sealed_to_protected(cv.member_no))), '') AS member_no
      FROM staging.billing_coverages cv
     WHERE since IS NULL OR cv.patient_no IN (SELECT patient_no FROM src)
  LOOP
    afya := mpi.find('ehr-mrn', r.patient_no);
    CONTINUE WHEN afya IS NULL OR r.member_no IS NULL;
    holder := mpi.register(afya, CASE WHEN r.payer_code = 'ORG-GOV' THEN 'sha' ELSE 'insurer/' || r.payer_code END,
                           r.member_no, 'billing');
    IF holder <> afya THEN
      INSERT INTO mpi.link_decision (kind, afya_id, other_afya_id, system, reason)
      VALUES ('conflict', afya, holder, CASE WHEN r.payer_code = 'ORG-GOV' THEN 'sha' ELSE 'insurer/' || r.payer_code END,
              'the same member number on two people');
      n_conflict := n_conflict + 1;
    ELSE
      n_cover := n_cover + 1;
    END IF;
  END LOOP;

  UPDATE mpi.sync_state SET synced_up_to = coalesce(upto, synced_up_to), synced_at = now() WHERE id = 1;

  -- Stored predictions made before the Afya ID: re-pointed through the legacy patient ID.
  UPDATE serving.risk_assessment ra SET patient_id = mpi.find('legacy', ra.patient_id)
   WHERE NOT mpi.valid_afya_id(ra.patient_id) AND mpi.find('legacy', ra.patient_id) IS NOT NULL;

  RETURN jsonb_build_object('known', n_known, 'linked', n_link, 'new', n_new, 'review', n_review,
                            'cover_identifiers', n_cover, 'conflicts', n_conflict);
END $$;

-- Merge: one Afya ID is retired and points at the survivor; its identifiers move. Split is the reverse, by identifier.
CREATE OR REPLACE FUNCTION mpi.merge(survivor text, retired text, why text, who text) RETURNS void
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF survivor = retired THEN RAISE EXCEPTION 'cannot merge an Afya ID into itself'; END IF;
  UPDATE mpi.identifier SET afya_id = survivor WHERE afya_id = retired AND active
     AND NOT EXISTS (SELECT 1 FROM mpi.identifier s WHERE s.afya_id = survivor AND s.system = identifier.system
                                                     AND s.value_hash = identifier.value_hash AND s.active);
  UPDATE mpi.identifier SET active = false WHERE afya_id = retired AND active;
  UPDATE mpi.person SET status = 'merged', merged_into = survivor WHERE afya_id = retired;
  UPDATE mpi.person SET merged_into = survivor WHERE merged_into = retired;
  INSERT INTO mpi.link_decision (kind, afya_id, other_afya_id, reason, decided_by) VALUES ('merge', survivor, retired, why, who);
END $$;

-- A reviewer's decision on a queued record: link it to a candidate (merge its provisional ID) or keep it separate.
CREATE OR REPLACE FUNCTION mpi.decide(item bigint, link_to text, who text) RETURNS void
  LANGUAGE plpgsql
  AS $$
DECLARE i mpi.review_item;
BEGIN
  SELECT * INTO i FROM mpi.review_item WHERE id = item AND status = 'open';
  IF NOT FOUND THEN RAISE EXCEPTION 'no open review item %', item; END IF;
  IF link_to IS NULL THEN
    UPDATE mpi.review_item SET status = 'kept_separate', decided_by = who, decided_at = now() WHERE id = item;
    INSERT INTO mpi.link_decision (kind, afya_id, reason, decided_by) VALUES ('new', i.afya_id, 'reviewed: a different person', who);
  ELSE
    PERFORM mpi.merge(link_to, i.afya_id, 'reviewed: the same person', who);
    UPDATE mpi.review_item SET status = 'linked', decided_by = who, decided_at = now() WHERE id = item;
  END IF;
END $$;

RESET ROLE;

-- Every patient ID changes once (to the Afya ID): the patient history snapshot starts again under the new IDs
-- (dbt recreates it on the next build). Before real data only.
DROP TABLE IF EXISTS history.patient_history;

-- Who may use the register: dbt (hdw_owner) maintains it; the Data API looks people up by hash (it never reads values)
-- and records reviewers' decisions through mpi.decide, which runs as the register's owner.
ALTER FUNCTION mpi.decide(bigint, text, text) SECURITY DEFINER SET search_path = pg_catalog, public;
ALTER FUNCTION mpi.merge(text, text, text, text) SECURITY DEFINER SET search_path = pg_catalog, public;
REVOKE ALL ON FUNCTION mpi.decide(bigint, text, text), mpi.merge(text, text, text, text), mpi.sync(),
  mpi.register(text, text, text, text, boolean) FROM PUBLIC;
GRANT USAGE ON SCHEMA mpi TO hdw_api;
GRANT SELECT ON mpi.system, mpi.person, mpi.review_item TO hdw_api;
GRANT SELECT (afya_id, system, value_hash, active, verified) ON mpi.identifier TO hdw_api;
GRANT EXECUTE ON FUNCTION mpi.find(text, text), mpi.identifier_hash(text, text), mpi.normalise(text),
  mpi.valid_afya_id(text), mpi.check_char(text), mpi.decide(bigint, text, text) TO hdw_api;
