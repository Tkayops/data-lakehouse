-- 041 mpi.sync(): make the candidate search indexable (a first load of ~460k patients did not finish).
--
-- Migration 032's mpi.sync() scored each new patient against every patient who shared a date of birth OR a phone.
-- The OR over an unindexed expression forced a full scan of the working table per patient (O(n^2)), and SIMBIS has
-- ~10,000 patients per year-only birthday (YYYY-01-01), so every date block was also huge.
--
-- Now candidates are blocked: the same date of birth AND a matching phonetic family or given name, or the same
-- phone (ignoring numbers shared by more than 20 patients, e.g. a reception phone). All three are indexed. The
-- scoring, thresholds, review flow and everything else are exactly migration 032's.
--
-- Behaviour difference: a candidate whose names agree only by trigram similarity (not by dmetaphone code) and who
-- shares a date of birth is no longer found. That is a small loss of recall on misspelt names; the record becomes
-- a separate person rather than a review item. Additive otherwise. DRAFT.

SET ROLE hdw_owner;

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
         mpi.find(p.id_system, p.patient_no) AS afya_id, true AS changed,
         dmetaphone(p.last_name) AS fam_dm, dmetaphone(p.first_name) AS giv_dm, mpi.normalise(p.phone) AS phone_n
    FROM mpi.patient_feed p
   WHERE since IS NULL OR p.updated_at > since;
  INSERT INTO src
  SELECT p.feed_key, p.src, p.id_system, p.patient_no,
         nullif(trim(governance.reveal(governance.sealed_to_protected(p.national_id))), ''),
         p.first_name, p.last_name, p.dob, p.gender, p.phone, p.home_facility, mpi.find(p.id_system, p.patient_no), false,
         dmetaphone(p.last_name), dmetaphone(p.first_name), mpi.normalise(p.phone)
    FROM mpi.patient_feed p
   WHERE since IS NOT NULL AND p.updated_at <= since
     AND (p.dob IN (SELECT dob FROM src) OR mpi.normalise(p.phone) IN (SELECT mpi.normalise(phone) FROM src));
  UPDATE src SET phone_n = NULL
   WHERE phone_n IN (SELECT phone_n FROM src WHERE phone_n IS NOT NULL GROUP BY phone_n HAVING count(*) > 20);
  CREATE INDEX ON src (dob, fam_dm);
  CREATE INDEX ON src (dob, giv_dm);
  CREATE INDEX ON src (phone_n) WHERE phone_n IS NOT NULL;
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
         AND ((s.dob = r.dob AND (s.fam_dm = r.fam_dm OR s.giv_dm = r.giv_dm))
              OR (s.phone_n IS NOT NULL AND s.phone_n = r.phone_n))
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

RESET ROLE;
