"""Integration tests for access grants and patient data validation (migration 040) against the running stack.

Self-contained: the tests build their own synthetic people (and the staging rows they are compared with) and remove
them afterwards, so they do not need the demo data. They need the owner login for that:

  docker compose --profile core run --rm -e TEST_ADMIN_DSN=postgresql://postgres:<pw>@warehouse:5432/hdw api \
      pytest -q tests/test_access_validation.py
"""
import asyncio
import os
import time
import uuid

import asyncpg
import httpx
import jwt
import pytest

API = os.environ.get("API_URL", "http://api:8000")
ADMIN_DSN = os.environ.get("TEST_ADMIN_DSN")
KEY = os.environ.get("HDW_COLUMN_KEY", "")
RUN = uuid.uuid4().hex[:8]

pytestmark = pytest.mark.skipif(not (os.environ.get("DEV_JWT_SECRET") and ADMIN_DSN),
                                reason="needs the running stack and TEST_ADMIN_DSN")


def token(roles, sub, scope="", org=None, clearance="N"):
    now = int(time.time())
    body = {"iss": "hdw-dev", "aud": "hdw-api", "sub": sub, "preferred_username": sub, "iat": now, "exp": now + 600,
            "realm_access": {"roles": roles}, "scope": scope, "clearance": clearance}
    if org:
        body["org_id"] = org
    return jwt.encode(body, os.environ["DEV_JWT_SECRET"], algorithm="HS256")


def call(method, path, tok, purpose=None, reason=None, json=None):
    headers = {"Authorization": f"Bearer {tok}"}
    if purpose:
        headers["X-Purpose-Of-Use"] = purpose
    if reason:
        headers["X-Access-Reason"] = reason
    return httpx.request(method, API + path, headers=headers, json=json, timeout=30)


def run_sql(fn):
    async def go():
        conn = await asyncpg.connect(ADMIN_DSN, server_settings={"hdw.column_key": KEY} if KEY else {})
        try:
            return await fn(conn)
        finally:
            await conn.close()
    return asyncio.run(go())


STEWARD = token(["data_steward"], f"steward-{RUN}", "user/*.rs", clearance="V")
ADMIN = token(["access_admin"], f"admin-{RUN}", "openid")


def steward(method, path, **kw):
    return call(method, path, STEWARD, purpose="HOPERAT", reason="integration test", **kw)


# Fixtures: three synthetic people ---------------------------------------------------------------------------------
NID_OK, NID_BAD = "73" + RUN[:6].translate(str.maketrans("abcdef", "123456")), "5" + RUN[:7].translate(str.maketrans("abcdef", "123456"))


@pytest.fixture(scope="module")
def people():
    """good: every layer agrees. bad: the build used a record whose birth date, phone and national ID differ.
    lone: a curated person with no source row."""
    ids = {}

    async def make(c):
        for k in ("good", "bad", "lone"):
            ids[k] = await c.fetchval("SELECT mpi.new_afya_id()")
            await c.execute("INSERT INTO mpi.person (afya_id) VALUES ($1)", ids[k])
            await c.execute(
                "INSERT INTO core.patient (patient_id, research_id, given_name, family_name, national_id, birth_date, sex, phone) "
                "VALUES ($1, governance.research_id($1), $2, 'Testperson', governance.protect($3), '1990-04-02', 'female', '0700000000')",
                ids[k], k.capitalize(), NID_OK)
        await c.execute("INSERT INTO core.patient_identifier VALUES ('ehr', $1, $2), ('ehr', $3, $4)",
                        f"T{RUN}-good", ids["good"], f"T{RUN}-bad", ids["bad"])
        await c.execute(
            "INSERT INTO staging.ehr_patients (patient_no, first_name, last_name, national_id, dob, gender, phone, updated_at) VALUES "
            "($1, 'Good', 'Testperson', governance.seal($3), '1990-04-02', 'F', '0700000000', now()),"
            "($2, 'Bad', 'Testperson', governance.seal($4), '1990-04-03', 'F', '0711111111', now())",
            f"T{RUN}-good", f"T{RUN}-bad", NID_OK, NID_BAD)

    async def drop(c):
        await c.execute("DELETE FROM staging.ehr_patients WHERE patient_no LIKE $1", f"T{RUN}-%")
        await c.execute("DELETE FROM validation.review WHERE afya_id = ANY($1)", list(ids.values()))
        await c.execute("DELETE FROM core.patient WHERE patient_id = ANY($1)", list(ids.values()))
        await c.execute("DELETE FROM mpi.person WHERE afya_id = ANY($1)", list(ids.values()))

    run_sql(make)
    yield ids
    run_sql(drop)


# Validation -------------------------------------------------------------------------------------------------------
def test_validation_is_for_stewards_and_needs_a_reason():
    clin = token(["clinician"], f"doc-{RUN}", "user/*.rs", clearance="R")
    assert call("GET", "/api/v1/validation/queue", clin, purpose="TREAT", reason="x").status_code == 403
    assert call("GET", "/api/v1/validation/queue", ADMIN, purpose="HOPERAT", reason="x").status_code == 403
    assert call("GET", "/api/v1/validation/queue", STEWARD, purpose="HOPERAT").status_code == 400
    assert call("GET", "/api/v1/validation/queue", "not-a-token", purpose="HOPERAT", reason="x").status_code == 401


def test_a_consistent_person_compares_clean(people):
    r = steward("GET", f"/api/v1/validation/patient/{people['good']}/compare")
    assert r.status_code == 200, r.text
    d = r.json()
    assert d["summary"]["status"] == "consistent" and d["summary"]["issues"] == []
    assert [s["system"] for s in d["sources"]] == ["ehr"] and d["sources"][0]["is_current"]
    assert all(f["status"] == "match" for f in d["fhir"]["fields"])


def test_a_build_error_is_found_and_the_national_id_is_never_returned(people):
    r = steward("GET", f"/api/v1/validation/patient/{people['bad']}/compare")
    assert r.status_code == 200, r.text
    d = r.json()
    assert d["summary"]["status"] == "discrepancies"
    assert set(d["sources"][0]["differing"]) == {"birth_date", "phone", "national_id"}
    assert NID_OK not in r.text and NID_BAD not in r.text      # compared, never shown


def test_a_person_with_no_source_row_is_flagged(people):
    d = steward("GET", f"/api/v1/validation/patient/{people['lone']}/compare").json()
    assert d["summary"]["status"] == "discrepancies" and d["sources"] == []


def test_the_queue_names_each_kind_and_filters(people):
    q = steward("GET", "/api/v1/validation/queue?status=all&limit=200").json()
    kinds = {i["afya_id"]: i["kind"] for i in q["items"]}
    assert kinds[people["bad"]] == "error" and kinds[people["lone"]] == "no_source" and people["good"] not in kinds
    only = steward("GET", "/api/v1/validation/queue?status=all&kind=no_source&limit=200").json()
    assert {i["kind"] for i in only["items"]} == {"no_source"}
    assert steward("GET", "/api/v1/validation/queue?status=bogus").status_code == 400


def test_a_verdict_is_logged_and_moves_the_person_to_reviewed(people):
    bad = steward("POST", f"/api/v1/validation/patient/{people['bad']}/verdict", json={"verdict": "discrepancy"})
    assert bad.status_code == 400                                           # a discrepancy says what is wrong
    assert steward("POST", f"/api/v1/validation/patient/{people['bad']}/verdict", json={"verdict": "maybe"}).status_code == 400
    assert steward("POST", f"/api/v1/validation/patient/{people['bad']}/verdict", json={"verdict": "verified", "fields": ["nope"]}).status_code == 400
    ok = steward("POST", f"/api/v1/validation/patient/{people['bad']}/verdict",
                 json={"verdict": "needs_fix", "fields": ["birth_date", "phone"], "note": "registration desk to confirm"})
    assert ok.status_code == 201 and ok.json()["reviewer"] == f"steward-{RUN}"
    assert set(ok.json()["auto_diff"]) == {"birth_date", "national_id", "phone"}
    hist = steward("GET", f"/api/v1/validation/patient/{people['bad']}/reviews").json()
    assert hist["count"] == 1 and hist["reviews"][0]["verdict"] == "needs_fix"
    reviewed = steward("GET", "/api/v1/validation/queue?status=reviewed&limit=200").json()
    assert people["bad"] in {i["afya_id"] for i in reviewed["items"]}
    opened = steward("GET", "/api/v1/validation/queue?status=open&limit=200").json()
    assert people["bad"] not in {i["afya_id"] for i in opened["items"]}


def test_the_verdict_log_cannot_be_edited_by_the_api_login():
    async def check(c):
        return await c.fetchrow("SELECT has_table_privilege('hdw_api','validation.review','UPDATE') u, "
                                "has_table_privilege('hdw_api','validation.review','DELETE') d, "
                                "has_function_privilege('hdw_api','validation.source_records()','EXECUTE') s")
    r = run_sql(check)
    assert (r["u"], r["d"], r["s"]) == (False, False, False)


# Access grants ----------------------------------------------------------------------------------------------------
def grant_body(who, **over):
    body = {"grantee_type": "user", "grantee_id": who, "label": "integration test", "endpoints": ["fhir:Patient"],
            "level": "deidentified", "purposes": ["HRESCH"], "expires_in_days": 5, "reason": "integration test"}
    return {**body, **over}


def make_grant(who, **over):
    r = call("POST", "/api/v1/access/grants", ADMIN, json=grant_body(who, **over))
    assert r.status_code == 201, r.text
    return r.json()["id"]


def patients(tok, purpose):
    return call("GET", "/fhir/Patient?_count=5", tok, purpose=purpose)


def test_only_an_access_admin_manages_grants():
    clin = token(["clinician"], f"doc-{RUN}", "user/*.rs")
    for tok in (clin, STEWARD):
        assert call("POST", "/api/v1/access/grants", tok, json=grant_body("someone")).status_code == 403
        assert call("GET", "/api/v1/access/grants", tok).status_code == 403
        assert call("GET", "/api/v1/access/endpoints", tok).status_code == 403
    # An access admin holds no data access of their own.
    assert patients(ADMIN, "HOPERAT").status_code == 403


def test_grant_input_is_validated():
    me = f"admin-{RUN}"
    cases = [
        (grant_body(me), "yourself"),
        (grant_body(f"g-{RUN}", endpoints=["fhir:Nope"]), "Unknown endpoint"),
        (grant_body(f"g-{RUN}", endpoints=[]), "endpoints"),
        (grant_body(f"g-{RUN}", level="consent"), "organisation"),
        (grant_body(f"g-{RUN}", level="aggregate"), "aggregate"),
        (grant_body(f"g-{RUN}", purposes=["ETREAT"]), "purposes"),
        (grant_body(f"g-{RUN}", purposes=[]), "purposes"),
        (grant_body(f"g-{RUN}", expires_in_days=400), "365"),
        (grant_body(f"g-{RUN}", expires_in_days=-1), "already"),
        (grant_body(f"g-{RUN}", expires_in_days=None), "end"),
        (grant_body(f"g-{RUN}", reason="x"), "reason"),
        (grant_body("bad id!"), "grantee_id"),
        (grant_body(f"g-{RUN}", grantee_type="robot"), "grantee_type"),
    ]
    for body, word in cases:
        r = call("POST", "/api/v1/access/grants", ADMIN, json=body)
        assert r.status_code == 400 and word.lower() in r.text.lower(), (word, r.text)


def test_a_grant_opens_exactly_what_it_names_then_revoke_closes_it():
    who = f"researcher-{RUN}"
    tok = token([], who)                                                # no role of their own
    assert patients(tok, "HRESCH").status_code == 403                   # nothing before the grant
    gid = make_grant(who)
    ok = patients(tok, "HRESCH")
    assert ok.status_code == 200 and ok.json()["entry"], ok.text
    for e in ok.json()["entry"]:                                        # de-identified: research ID, no name
        assert "name" not in e["resource"] and e["resource"]["id"].startswith("R")
    assert patients(tok, "TREAT").status_code == 403                    # not a granted purpose
    assert call("GET", "/fhir/Encounter?_count=1", tok, purpose="HRESCH").status_code == 403   # not a granted endpoint
    assert call("POST", "/api/v1/access/grants", ADMIN, json=grant_body(who)).status_code == 409  # identical and active
    mine = call("GET", "/api/v1/access/mine", tok).json()
    assert [g["id"] for g in mine["grants"]] == [gid] and mine["roles"] == []
    assert call("POST", f"/api/v1/access/grants/{gid}/revoke", ADMIN, json={}).status_code == 400   # a reason is needed
    r = call("POST", f"/api/v1/access/grants/{gid}/revoke", ADMIN, json={"reason": "test over"})
    assert r.status_code == 200 and r.json()["revoked_by"] == f"admin-{RUN}"
    assert patients(tok, "HRESCH").status_code == 403                   # at once
    assert call("POST", f"/api/v1/access/grants/{gid}/revoke", ADMIN, json={"reason": "again"}).status_code == 404
    listed = call("GET", f"/api/v1/access/grants?state=revoked&grantee_id={who}", ADMIN).json()
    assert [g["id"] for g in listed["grants"]] == [gid]                 # kept, with who and why


def test_a_higher_level_grant_shows_the_identified_record():
    who = f"auditor2-{RUN}"
    tok = token([], who)
    gid = make_grant(who, level="full", purposes=["HOPERAT"])
    r = patients(tok, "HOPERAT")
    assert r.status_code == 200 and any("name" in e["resource"] for e in r.json()["entry"])
    call("POST", f"/api/v1/access/grants/{gid}/revoke", ADMIN, json={"reason": "test over"})


def test_a_grant_for_an_organisation_applies_to_its_users_and_still_needs_consent():
    org = f"ORG-T{RUN}".upper()
    gid = make_grant(org, grantee_type="organisation", level="consent", purposes=["TREAT"])
    tok = token([], f"orguser-{RUN}", org=org)
    r = patients(tok, "TREAT")
    assert r.status_code == 200 and r.json()["entry"] == []             # nobody has consented to this organisation
    assert patients(token([], f"outsider-{RUN}"), "TREAT").status_code == 403
    call("POST", f"/api/v1/access/grants/{gid}/revoke", ADMIN, json={"reason": "test over"})


def test_an_expired_grant_stops_working():
    who = f"shortlived-{RUN}"
    gid = make_grant(who)
    run_sql(lambda c: c.execute("UPDATE access.access_grant SET expires_at = now() - interval '1 minute', "
                                "created_at = now() - interval '2 days' WHERE id = $1", gid))
    time.sleep(11)                                                      # the grant cache lasts 10 seconds
    assert patients(token([], who), "HRESCH").status_code == 403


def test_a_token_cannot_name_its_own_grant():
    forged = token(["grant:1", "grant:999999"], f"forger-{RUN}", "user/*.rs")
    assert patients(forged, "HRESCH").status_code == 403


def test_the_stewards_research_view_ignores_the_stewards_own_grants(people):
    who = f"steward-{RUN}"
    gid = make_grant(who, endpoints=["fhir:*"], level="full", purposes=["HRESCH"])
    r = steward("GET", f"/api/v1/afya/{people['good']}/timeline", )
    assert r.status_code == 200
    headers = {"Authorization": f"Bearer {STEWARD}", "X-Purpose-Of-Use": "HOPERAT", "X-Access-Reason": "t", "X-View": "research"}
    rv = httpx.get(f"{API}/api/v1/afya/{people['good']}/timeline", headers=headers, timeout=30)
    assert rv.status_code == 200 and rv.json()["afya_id"] is None and "name" not in (rv.json()["patient"] or {})
    call("POST", f"/api/v1/access/grants/{gid}/revoke", ADMIN, json={"reason": "test over"})
