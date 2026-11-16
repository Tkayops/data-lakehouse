"""Integration tests against the running stack (docker compose --profile core --profile pipeline).
Run inside the api container:  docker compose run --rm -e TEST_ADMIN_DSN=... api pytest -q tests"""
import os
import time

import asyncpg
import httpx
import jwt
import pytest

API = os.environ.get("API_URL", "http://api:8000")
ADMIN_DSN = os.environ.get("TEST_ADMIN_DSN")      # owner login, used only to find test fixtures
API_DSN = os.environ.get("DB_DSN")                 # the API's own login, subject to row-level security
SCOPES = {"clinician": "user/*.rs", "claims_officer": "user/*.rs hdw/*.read", "finance_analyst": "hdw/*.read",
          "data_scientist": "hdw/*.read user/*.rs", "partner": "user/*.rs hdw/claims.read hdw/core.read hdw/mart.read",
          "auditor": "hdw/audit.read", "executive": "hdw/mart.read", "sales_analyst": "hdw/*.read"}

pytestmark = pytest.mark.skipif(not os.environ.get("DEV_JWT_SECRET"), reason="needs the running stack")


def token(role, **claims):
    now = int(time.time())
    body = {"iss": "hdw-dev", "aud": "hdw-api", "sub": f"dev-{role}", "iat": now, "exp": now + 600,
            "realm_access": {"roles": [role]}, "scope": SCOPES.get(role, ""), "facility_ids": [], "clearance": "N",
            "sensitivity": [], **claims}
    return jwt.encode(body, os.environ["DEV_JWT_SECRET"], algorithm="HS256")


def get(path, role=None, purpose=None, **claims):
    headers = {}
    if role:
        headers["Authorization"] = f"Bearer {token(role, **claims)}"
    if purpose:
        headers["X-Purpose-Of-Use"] = purpose
    return httpx.get(API + path, headers=headers, timeout=30)


def sql(query, *args, dsn=None):
    import asyncio

    async def run():
        conn = await asyncpg.connect(dsn or ADMIN_DSN)
        try:
            return await conn.fetch(query, *args)
        finally:
            await conn.close()
    return asyncio.run(run())


CLIN = dict(role="clinician", facility_ids=["F001"], clearance="R")


def test_health():
    r = get("/health")
    assert r.status_code == 200 and r.json()["status"] == "ok"


def test_token_required():
    r = get("/fhir/Encounter")
    assert r.status_code == 401 and r.json()["resourceType"] == "OperationOutcome"


def test_clinician_sees_only_own_facility_and_allowed_labels():
    r = get("/fhir/Encounter?class=IMP&_count=100", purpose="TREAT", **CLIN)
    assert r.status_code == 200, r.text
    entries = r.json()["entry"]
    assert len(entries) > 50
    for e in entries:
        res = e["resource"]
        assert res["serviceProvider"]["reference"] == "Organization/F001"
        codes = {s["code"] for s in res.get("meta", {}).get("security", [])}
        assert "V" not in codes and not codes & {"HIV", "PSY", "ETH"}


def test_lower_clearance_sees_no_restricted_records():
    r = get("/fhir/Encounter?class=IMP&_count=100", purpose="TREAT", role="clinician", facility_ids=["F001"], clearance="N")
    codes = {s["code"] for e in r.json()["entry"] for s in e["resource"].get("meta", {}).get("security", [])}
    assert "R" not in codes


def test_wrong_purpose_denied_with_reason():
    r = get("/fhir/Encounter", purpose="HPAYMT", **CLIN)
    assert r.status_code == 403
    assert any("purpose" in i["diagnostics"] for i in r.json()["issue"])


def _deny_all_patient():
    rows = sql("""SELECT a.encounter_id, a.patient_id FROM clinical_inpatient.admission a
                  JOIN governance.consent c ON c.patient_id = a.patient_id AND c.status = 'active'
                   AND c.provision_type = 'deny' AND cardinality(c.purposes) = 0
                  WHERE a.facility_id = 'F001' AND a.confidentiality IN ('N', 'R') AND cardinality(a.sensitivity) = 0
                  LIMIT 1""")
    if not rows:
        pytest.skip("no patient with a deny-all consent at F001 in the sample data")
    return rows[0]["encounter_id"].replace(":", "."), rows[0]["patient_id"]


def test_consent_denial_and_break_glass():
    enc, pid = _deny_all_patient()
    assert get(f"/fhir/Encounter/{enc}", purpose="TREAT", **CLIN).status_code == 404     # hidden by row-level security
    assert get(f"/fhir/Encounter?patient={pid}", purpose="TREAT", **CLIN).status_code == 403  # refused by policy
    r = get(f"/fhir/Encounter/{enc}", purpose="ETREAT", **CLIN)                           # emergency override
    assert r.status_code == 200, r.text
    for _ in range(20):  # the audit sink is asynchronous
        events = get(f"/api/v1/audit?patient_id={pid}&alerts=break_glass", role="auditor", purpose="HOPERAT").json()["events"]
        if events:
            break
        time.sleep(1)
    assert events and events[0]["subject_id"] == "dev-clinician" and events[0]["purpose"] == "ETREAT"


def test_finance_analyst_gets_aggregates_not_records():
    assert get("/api/v1/datasets/clinical_inpatient/admission", role="finance_analyst", purpose="HOPERAT").status_code == 403
    r = get("/api/v1/kpis/inpatient", role="finance_analyst", purpose="HOPERAT")
    assert r.status_code == 200 and len(r.json()["months"]) >= 6
    r = get("/api/v1/datasets/finance/invoice?limit=5", role="finance_analyst", purpose="HOPERAT")
    assert r.status_code == 200 and r.json()["access_level"] == "full"


def test_data_scientist_gets_deidentified_rows():
    r = get("/api/v1/datasets/claims/claim?limit=50", role="data_scientist", purpose="HRESCH")
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["access_level"] == "deidentified" and "denial_reason" in body["masked_columns"]
    assert all(row["patient_id"] is None or row["patient_id"].startswith("R") for row in body["rows"])
    assert get("/api/v1/datasets/claims/claim?patient_id=P1", role="data_scientist", purpose="HRESCH").status_code == 400
    p = get("/fhir/Patient?_count=5", role="data_scientist", purpose="HRESCH").json()["entry"][0]["resource"]
    assert p["id"].startswith("R") and "name" not in p and len(p.get("birthDate", "1900")) == 4


def test_claims_officer_gets_coded_clinical_data():
    r = get("/api/v1/datasets/clinical_outpatient/visit?limit=5", role="claims_officer", purpose="HPAYMT")
    assert r.status_code == 200 and "note" in r.json()["masked_columns"]
    p = get("/fhir/Patient?_count=1", role="claims_officer", purpose="HPAYMT").json()["entry"][0]["resource"]
    assert "name" in p


def test_partner_sees_only_its_members_and_no_aggregates():
    r = get("/api/v1/datasets/claims/claim?limit=200", role="partner", purpose="HPAYMT", org_id="ORG-PAYA")
    assert r.status_code == 200 and r.json()["rows"]
    assert {row["payer_org"] for row in r.json()["rows"]} == {"ORG-PAYA"}
    assert get("/api/v1/kpis/claims", role="partner", purpose="HPAYMT", org_id="ORG-PAYA").status_code == 403


def test_keyset_paging_and_tamper_proof_cursor():
    first = get("/api/v1/datasets/sales/sales_order?limit=50", role="sales_analyst", purpose="HOPERAT").json()
    assert first["next"]
    second = get(first["next"], role="sales_analyst", purpose="HOPERAT").json()
    assert second["rows"][0]["order_id"] > first["rows"][-1]["order_id"]
    bad = get("/api/v1/datasets/sales/sales_order?after=AAAA", role="sales_analyst", purpose="HOPERAT")
    assert bad.status_code == 400


def test_finance_analyst_cannot_read_sales_records():
    assert get("/api/v1/datasets/sales/sales_order", role="finance_analyst", purpose="HOPERAT").status_code == 403


def test_unknown_columns_and_filters_rejected():
    r = get('/api/v1/datasets/sales/sales_order?columns=order_id;drop table x', role="sales_analyst", purpose="HOPERAT")
    assert r.status_code == 400
    r = get("/api/v1/datasets/sales/sales_order?total=5", role="sales_analyst", purpose="HOPERAT")
    assert r.status_code == 400


def test_catalog_lists_only_permitted_datasets():
    names = {d["dataset"] for d in get("/api/v1/catalog", role="finance_analyst", purpose="HOPERAT").json()["datasets"]}
    assert "finance.invoice" in names and "mart.inpatient_monthly" in names
    assert "clinical_inpatient.admission" not in names


def test_audit_endpoint_is_auditor_only():
    assert get("/api/v1/audit", role="finance_analyst", purpose="HOPERAT").status_code == 403
    r = get("/api/v1/audit?limit=5", role="auditor", purpose="HOPERAT")
    assert r.status_code == 200 and r.json()["count"] > 0


def test_database_fails_closed_without_session_context():
    assert sql("SELECT count(*) AS n FROM clinical_inpatient.admission", dsn=API_DSN)[0]["n"] == 0
    assert sql("SELECT count(*) AS n FROM claims.claim", dsn=API_DSN)[0]["n"] == 0
