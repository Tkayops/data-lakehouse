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
          "auditor": "hdw/audit.read", "executive": "hdw/mart.read", "sales_analyst": "hdw/*.read",
          "data_steward": "user/*.rs"}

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


# FHIR types and KPI areas added with the planning-whiteboard data --------------------------------------
FHIR_AND_DATA = "user/*.rs hdw/*.read"
NEW_FHIR_TYPES = ["ServiceRequest", "Observation", "DiagnosticReport", "DocumentReference", "Procedure", "Medication",
                  "MedicationRequest", "MedicationDispense", "Device", "Location"]


def test_new_fhir_types_search_and_read():
    for rtype in NEW_FHIR_TYPES:
        r = get(f"/fhir/{rtype}?_count=2", purpose="TREAT", **CLIN)
        assert r.status_code == 200, rtype
        entries = r.json().get("entry", [])
        assert entries, f"no {rtype} visible to a clinician at F001"
        rid = entries[0]["resource"]["id"]
        one = get(f"/fhir/{rtype}/{rid}", purpose="TREAT", **CLIN)
        assert one.status_code == 200 and one.json()["resourceType"] == rtype


def test_observation_category_selects_lab_or_vital_signs():
    lab = get("/fhir/Observation?category=laboratory&_count=5", purpose="TREAT", **CLIN).json()["entry"]
    vitals = get("/fhir/Observation?category=vital-signs&_count=5", purpose="TREAT", **CLIN).json()["entry"]
    assert {e["resource"]["category"][0]["coding"][0]["code"] for e in lab} == {"laboratory"}
    assert {e["resource"]["category"][0]["coding"][0]["code"] for e in vitals} == {"vital-signs"}
    assert get("/fhir/Observation?category=blood", purpose="TREAT", **CLIN).status_code == 400
    assert get("/fhir/Encounter?class=AMB&_count=2", purpose="TREAT", **CLIN).status_code == 200


def test_hiv_labelled_tests_and_medicines_need_the_label():
    for path in ("/fhir/ServiceRequest?code=25836-8&_count=20", "/fhir/MedicationRequest?medication=Medication/D011&_count=20"):
        assert not get(path, purpose="TREAT", **CLIN).json().get("entry"), path
        with_label = get(path, purpose="TREAT", sensitivity=["HIV"], **CLIN).json().get("entry")
        assert with_label and all(any(s["code"] == "HIV" for s in e["resource"]["meta"]["security"]) for e in with_label)


def test_preauthorisation_approver_is_masked_below_full_claims_access():
    def approvers(role, purpose):
        r = get("/fhir/Claim?use=preauthorization&_count=5", role=role, purpose=purpose, scope=FHIR_AND_DATA)
        assert r.status_code == 200
        return [x for e in r.json()["entry"] for x in e["resource"].get("extension", []) if x["url"] == "urn:hdw:approver"]
    assert approvers("claims_officer", "HPAYMT")
    assert not approvers("finance_analyst", "HPAYMT")
    r = get("/fhir/Claim?use=claim&_count=5", role="claims_officer", purpose="HPAYMT")
    assert r.status_code == 200 and all(e["resource"]["use"] == "claim" for e in r.json()["entry"])


def test_new_domains_follow_the_role_matrix():
    r = get("/fhir/ServiceRequest?_count=1", role="finance_analyst", purpose="HOPERAT", scope=FHIR_AND_DATA)
    assert r.status_code == 403
    assert any("aggregate access only" in i.get("diagnostics", "") for i in r.json()["issue"])
    assert get("/fhir/Device?_count=1", role="claims_officer", purpose="HPAYMT").status_code == 403
    assert get("/fhir/ChargeItem?code=theatre&_count=1", role="claims_officer", purpose="HPAYMT").status_code == 200


def test_new_kpi_areas():
    for area in ("costs", "insurance", "investigations", "theatre", "pharmacy", "operations"):
        r = get(f"/api/v1/kpis/{area}", role="executive", purpose="HOPERAT")
        assert r.status_code == 200 and r.json()["months"], area
    assert get("/api/v1/kpis/pharmacy", role="sales_analyst", purpose="HOPERAT").status_code == 403


# Search over clinical notes (phase 3) ------------------------------------------------------------
def test_notes_search_finds_highlights_and_pages():
    r = get("/api/v1/notes/search?q=malaria&_count=5", purpose="TREAT", **CLIN)
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["count"] == 5 and body["next"]
    assert all(x["facility"] == "F001" and "**" in x["snippet"] for x in body["results"])
    page2 = get(body["next"], purpose="TREAT", **CLIN).json()
    assert page2["count"] > 0 and not {x["note"] for x in page2["results"]} & {x["note"] for x in body["results"]}
    only = get("/api/v1/notes/search?q=malaria&type=discharge_summary", purpose="TREAT", **CLIN).json()
    assert only["count"] > 0 and {x["type"] for x in only["results"]} == {"discharge_summary"}


def test_notes_search_hides_labelled_notes_without_the_label():
    rows = sql("""SELECT a.patient_id, a.encounter_id, a.facility_id FROM clinical_inpatient.admission a
                    JOIN clinical_inpatient.discharge_summary d ON d.encounter_id = a.encounter_id
                    JOIN core.patient p ON p.patient_id = a.patient_id
                   WHERE 'HIV' = ANY (a.sensitivity) AND a.confidentiality IN ('N', 'R')
                     AND p.confidentiality IN ('N', 'R') AND p.sensitivity <@ ARRAY['HIV'] LIMIT 1""")
    if not rows:
        pytest.skip("no HIV-labelled discharge summary in the demo data")
    patient, encounter = rows[0]["patient_id"], rows[0]["encounter_id"]
    clin = {**CLIN, "facility_ids": [rows[0]["facility_id"]]}
    path = f"/api/v1/notes/search?q=admitted&type=discharge_summary&patient={patient}&_count=100"
    seen = lambda claims: {x["encounter"] for x in get(path, purpose="TREAT", **{**clin, **claims}).json()["results"]}
    target = "Encounter/" + encounter.replace(":", ".")  # FHIR ids use '.' for ':' (app/fhir.py fid)
    assert target not in seen({})
    assert target in seen({"sensitivity": ["HIV"]})


def test_notes_search_refused_where_note_text_is_masked():
    for role, purpose in (("data_scientist", "HRESCH"), ("claims_officer", "HPAYMT")):
        r = get("/api/v1/notes/search?q=malaria", role=role, purpose=purpose, facility_ids=["F001"])
        assert r.status_code == 403 and "masked" in " ".join(r.json()["reasons"]), (role, r.text)
    assert get("/api/v1/notes/search?q=malaria", role="finance_analyst", purpose="HOPERAT").status_code == 403


def test_notes_search_validates_input():
    assert get("/api/v1/notes/search?q=a", purpose="TREAT", **CLIN).status_code == 400
    assert get("/api/v1/notes/search?q=malaria&type=letters", purpose="TREAT", **CLIN).status_code == 400


def test_fhir_content_search_and_read_of_notes():
    import base64

    r = get("/fhir/DocumentReference?_content=malaria&_count=3", purpose="TREAT", **CLIN)
    assert r.status_code == 200, r.text
    bundle = r.json()
    assert bundle["resourceType"] == "Bundle" and len(bundle["entry"]) == 3
    doc = bundle["entry"][0]["resource"]
    text = base64.b64decode(doc["content"][0]["attachment"]["data"]).decode()
    assert doc["resourceType"] == "DocumentReference" and "malaria" in text.lower()
    assert bundle["entry"][0]["search"]["score"] > 0
    again = get(f"/fhir/DocumentReference/{doc['id']}", purpose="TREAT", **CLIN)
    assert again.status_code == 200 and again.json()["content"] == doc["content"]
    refused = get("/fhir/DocumentReference?_content=malaria", role="data_scientist", purpose="HRESCH")
    assert refused.status_code == 403 and refused.json()["resourceType"] == "OperationOutcome"
    assert get(f"/fhir/DocumentReference/{doc['id']}", role="claims_officer", purpose="HPAYMT",
               facility_ids=["F001"]).status_code == 403
    cap = get("/fhir/metadata").json()
    params = next(x for x in cap["rest"][0]["resource"] if x["type"] == "DocumentReference")["searchParam"]
    assert any(p["name"] == "_content" for p in params)


# Readmission risk (pilot week 3) ---------------------------------------------------------------------------
def post(path, role=None, purpose=None, **claims):
    headers = {"Authorization": f"Bearer {token(role, **claims)}"} if role else {}
    if purpose:
        headers["X-Purpose-Of-Use"] = purpose
    return httpx.post(API + path, headers=headers, timeout=120)


def _scoreable_stay(facility="F001"):
    return sql("""SELECT a.encounter_id FROM clinical_inpatient.admission a JOIN core.patient p ON p.patient_id = a.patient_id
                   WHERE a.facility_id = $1 AND a.status <> 'cancelled' AND a.discharged_at IS NOT NULL
                     AND coalesce(a.discharge_disposition, '') NOT IN ('deceased', 'transferred')
                     AND a.confidentiality = 'N' AND cardinality(a.sensitivity) = 0
                     AND p.confidentiality = 'N' AND cardinality(p.sensitivity) = 0
                   ORDER BY a.discharged_at DESC LIMIT 1""", facility)[0]["encounter_id"]


def test_readmission_risk_scores_stores_and_reads_back():
    enc = _scoreable_stay().replace(":", ".")
    r = post(f"/fhir/Encounter/{enc}/$readmission-risk", purpose="TREAT", **CLIN)
    if r.status_code == 503:
        pytest.skip(f"no model available: {r.json()['issue'][0]['diagnostics']}")
    assert r.status_code == 201, r.text
    ra = r.json()
    assert ra["resourceType"] == "RiskAssessment" and ra["encounter"]["reference"] == f"Encounter/{enc}"
    assert 0 <= ra["prediction"][0]["probabilityDecimal"] <= 1
    assert ra["prediction"][0]["qualitativeRisk"]["coding"][0]["code"] in ("high", "low")
    assert ra["status"] == "final" or ra["note"]  # an unapproved model always says so
    found = get(f"/fhir/RiskAssessment?encounter=Encounter/{enc}", purpose="TREAT", **CLIN).json()
    assert ra["id"] in {e["resource"]["id"] for e in found["entry"]}
    assert get(f"/fhir/RiskAssessment/{ra['id']}", purpose="TREAT", **CLIN).status_code == 200
    # another facility's clinician sees neither the stay nor its assessment
    other = dict(role="clinician", facility_ids=["F002"], clearance="R")
    assert post(f"/fhir/Encounter/{enc}/$readmission-risk", purpose="TREAT", **other).status_code == 404
    assert get(f"/fhir/RiskAssessment/{ra['id']}", purpose="TREAT", **other).status_code == 404


def test_readmission_risk_is_for_care_only():
    enc = _scoreable_stay().replace(":", ".")
    path = f"/fhir/Encounter/{enc}/$readmission-risk"
    assert post(path, role="claims_officer", purpose="HPAYMT", facility_ids=["F001"]).status_code == 403
    assert post(path, role="data_scientist", purpose="TREAT").status_code == 403
    assert post(path, role="data_scientist", purpose="HRESCH").status_code == 403
    assert post(path, purpose="TREAT").status_code == 401  # no token
    open_stay = sql("""SELECT encounter_id FROM clinical_inpatient.admission WHERE facility_id = 'F001'
                         AND discharged_at IS NULL AND status <> 'cancelled' AND confidentiality = 'N'
                         AND cardinality(sensitivity) = 0 LIMIT 1""")
    if open_stay:
        r = post(f"/fhir/Encounter/{open_stay[0]['encounter_id'].replace(':', '.')}/$readmission-risk", purpose="TREAT", **CLIN)
        assert r.status_code == 422, r.text


# Bulk export ($export) ------------------------------------------------------------------------------
PARTNER = dict(role="partner", org_id="ORG-HIE1")


def export_req(method, path, role, purpose=None, prefer=True, **claims):
    headers = {"Authorization": f"Bearer {token(role, **claims)}", "Accept": "application/fhir+json"}
    if purpose:
        headers["X-Purpose-Of-Use"] = purpose
    if prefer:
        headers["Prefer"] = "respond-async"
    return httpx.request(method, path if path.startswith("http") else API + path, headers=headers, timeout=60)


def run_export(path, purpose, **who):
    r = export_req("GET", path, purpose=purpose, **who)
    assert r.status_code == 202, r.text
    status_url = r.headers["Content-Location"]
    for _ in range(120):
        s = export_req("GET", status_url, prefer=False, **who)
        if s.status_code == 200:
            return status_url, s.json()
        assert s.status_code == 202, s.text
        time.sleep(0.5)
    raise AssertionError("export did not finish")


def ndjson(url, **who):
    r = export_req("GET", url, prefer=False, **who)
    assert r.status_code == 200 and r.headers["content-type"].startswith("application/fhir+ndjson")
    import json
    return [json.loads(line) for line in r.text.splitlines() if line]


def test_bulk_export_partner_gets_consented_patients_only():
    status_url, manifest = run_export("/fhir/Patient/$export?_type=Patient,Encounter", "TREAT", **PARTNER)
    files = {o["type"]: o for o in manifest["output"]}
    assert set(files) == {"Patient", "Encounter"} and manifest["requiresAccessToken"] is True
    patients = ndjson(files["Patient"]["url"], **PARTNER)
    assert len(patients) == files["Patient"]["count"] > 0
    # Exactly what the same partner sees by searching, page by page.
    seen, url = set(), "/fhir/Patient?_count=100"
    while url:
        b = get(url.replace(API, ""), purpose="TREAT", **PARTNER).json()
        seen |= {e["resource"]["id"] for e in b.get("entry") or []}
        url = next((link["url"] for link in b["link"] if link["relation"] == "next"), None)
    assert {p["id"] for p in patients} == seen
    # Someone else cannot poll or download it.
    assert export_req("GET", status_url, prefer=False, role="partner", org_id="ORG-HIE1", sub="dev-partner-2").status_code == 404
    assert export_req("GET", files["Patient"]["url"], prefer=False, role="partner", org_id="ORG-HIE1",
                      sub="dev-partner-2").status_code == 404


def test_bulk_export_data_scientist_is_deidentified():
    _, manifest = run_export("/fhir/Patient/$export?_type=Patient", "HRESCH", role="data_scientist")
    patients = ndjson(manifest["output"][0]["url"], role="data_scientist")
    assert patients and all("name" not in p and "telecom" not in p and "address" not in p for p in patients)
    assert all(i["system"] != "urn:hdw:national-id" for p in patients for i in p.get("identifier", []))
    assert all(len(p.get("birthDate", "")) <= 4 for p in patients)


def test_bulk_export_refused_for_clinician_and_without_prefer():
    assert export_req("GET", "/fhir/$export?_type=Encounter", purpose="TREAT", **CLIN).status_code == 403
    assert export_req("GET", "/fhir/$export", purpose="TREAT", prefer=False, **PARTNER).status_code == 400
    assert export_req("GET", "/fhir/$export?_since=2026-01-01", purpose="TREAT", **PARTNER).status_code == 400


def test_bulk_export_cancel_deletes_it():
    r = export_req("GET", "/fhir/$export?_type=Observation", purpose="HRESCH", role="data_scientist", sub="dev-ds-cancel")
    assert r.status_code == 202
    status_url = r.headers["Content-Location"]
    assert export_req("DELETE", status_url, prefer=False, role="data_scientist", sub="dev-ds-cancel").status_code == 202
    assert export_req("GET", status_url, prefer=False, role="data_scientist", sub="dev-ds-cancel").status_code == 404


# Afya ID: identifier search, the whole record, the research view -------------------------------------------
def keyed_sql(query, *args):
    """As the owner login, with the column key (the API container has it): to read a test patient's identifiers."""
    import asyncio

    async def run():
        conn = await asyncpg.connect(ADMIN_DSN, server_settings={"hdw.column_key": os.environ["HDW_COLUMN_KEY"]})
        try:
            await conn.execute("SET ROLE hdw_owner")
            return await conn.fetch(query, *args)
        finally:
            await conn.close()
    return asyncio.run(run())


def afya_patient(cover="ORG-GOV"):
    """A patient at F001 with cover from this payer (ORG-GOV: an SHA number): their Afya ID and identifiers, read
    inside the warehouse."""
    rows = keyed_sql("""
        SELECT pi.patient_id AS afya, p.patient_no AS mrn,
               governance.reveal(governance.sealed_to_protected(p.national_id)) AS nid,
               c.payer_code AS payer, governance.reveal(governance.sealed_to_protected(c.member_no)) AS member
          FROM staging.ehr_patients p JOIN core.patient_identifier pi ON pi.source_patient_id = p.patient_no
          JOIN core.patient cp ON cp.patient_id = pi.patient_id
          JOIN staging.billing_coverages c ON c.patient_no = p.patient_no AND (c.payer_code = 'ORG-GOV') = ($1 = 'ORG-GOV')
         WHERE p.home_facility = 'F001' AND cp.confidentiality = 'N' AND cardinality(cp.sensitivity) = 0
           AND NOT EXISTS (SELECT 1 FROM governance.consent g WHERE g.patient_id = pi.patient_id AND g.provision_type = 'deny')
         ORDER BY p.patient_no LIMIT 1""", cover)
    assert rows, "no suitable test patient"
    return dict(rows[0])


def lookup(identifier, purpose, **who):
    headers = {"Authorization": f"Bearer {token(**who)}", "X-Purpose-Of-Use": purpose,
               "Content-Type": "application/x-www-form-urlencoded"}
    from urllib.parse import urlencode
    return httpx.post(API + "/fhir/Patient/_search", headers=headers, content=urlencode({"identifier": identifier}), timeout=30)


def test_every_identifier_finds_the_same_afya_id():
    p, q = afya_patient(), afya_patient("other")
    assert lookup(f"insurer/{q['payer']}|{q['member']}", "TREAT", **CLIN).json()["entry"][0]["resource"]["id"] == q["afya"]
    for ident in (f"national-id|{p['nid']}", f"ehr-mrn|{p['mrn']}", f"sha|{p['member']}",
                  f"https://afya.health/id/national-id|{p['nid']}", f"afya|{p['afya']}"):
        r = lookup(ident, "TREAT", **CLIN)
        assert r.status_code == 200, (ident.split("|")[0], r.status_code)
        assert [e["resource"]["id"] for e in r.json()["entry"]] == [p["afya"]], ident.split("|")[0]
    patient = r.json()["entry"][0]["resource"]
    assert {"system": "https://afya.health/id/afya", "value": p["afya"]} in patient["identifier"]
    # Spacing and dashes do not matter.
    spaced = " ".join(p["nid"][i:i + 3] for i in range(0, len(p["nid"]), 3))
    assert lookup(f"national-id|{spaced}", "TREAT", **CLIN).json()["total"] == 1


def test_unknown_and_hidden_people_look_the_same():
    p = afya_patient()
    unknown = lookup("national-id|00000000000", "TREAT", **CLIN)
    hidden = lookup(f"national-id|{p['nid']}", "TREAT", role="clinician", facility_ids=["F999"], clearance="R")
    assert unknown.status_code == hidden.status_code == 200
    assert unknown.json()["total"] == hidden.json()["total"] == 0


def test_lookup_refusals():
    p = afya_patient()
    assert lookup(f"national-id|{p['nid']}", "HPAYMT", role="claims_officer").status_code == 403
    assert lookup(f"sha|{p['member']}", "HPAYMT", role="claims_officer").json()["total"] == 1
    assert lookup(f"national-id|{p['nid']}", "HRESCH", role="data_scientist").status_code == 403
    assert lookup("nonsense|1", "TREAT", **CLIN).status_code == 400
    assert get(f"/fhir/Patient?identifier=national-id|{p['nid']}", purpose="TREAT", **CLIN).status_code == 400


def everything(afya, purpose, view=None, reason=None, **who):
    headers = {"Authorization": f"Bearer {token(**who)}", "X-Purpose-Of-Use": purpose}
    if reason:
        headers["X-Access-Reason"] = reason
    if view:
        headers["X-View"] = view
    return httpx.get(f"{API}/fhir/Patient/{afya}/$everything", headers=headers, timeout=60)


def test_everything_returns_the_whole_record():
    p = afya_patient()
    r = everything(p["afya"], "TREAT", **CLIN)
    assert r.status_code == 200
    kinds = {e["resource"]["resourceType"] for e in r.json()["entry"]}
    assert {"Patient", "Encounter"} <= kinds
    refs = {e["resource"].get("subject", e["resource"].get("patient", e["resource"].get("beneficiary", {}))).get("reference")
            for e in r.json()["entry"] if e["resource"]["resourceType"] != "Patient"}
    assert refs <= {f"Patient/{p['afya']}", None}


def test_research_view_is_for_stewards_and_matches_research():
    p = afya_patient()
    steward = dict(role="data_steward", clearance="V")
    assert everything(p["afya"], "HOPERAT", **steward).status_code == 400          # a steward must give a reason
    own = everything(p["afya"], "HOPERAT", reason="test 1", **steward).json()["entry"]
    research = everything(p["afya"], "HOPERAT", view="research", reason="test 1", **steward).json()["entry"]
    me = next(e["resource"] for e in own if e["resource"]["resourceType"] == "Patient")
    them = next(e["resource"] for e in research if e["resource"]["resourceType"] == "Patient")
    assert "name" in me and "name" not in them and them["id"].startswith("R") and len(them.get("birthDate", "")) == 4
    assert everything(p["afya"], "TREAT", view="research", **CLIN).status_code == 403
    t = httpx.get(f"{API}/api/v1/afya/{p['afya']}/timeline", timeout=60,
                  headers={"Authorization": f"Bearer {token(**CLIN)}", "X-Purpose-Of-Use": "TREAT"}).json()
    dates = [e["date"] for e in t["events"] if e["date"]]
    assert t["count"] > 0 and dates == sorted(dates, reverse=True)
