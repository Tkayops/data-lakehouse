"""Unit tests: masking and FHIR mapping. No services needed."""
from datetime import date

from app import fhir
from app.db import context_settings, quote_ident
from app.auth import Subject
from app.masking import filter_allowed, select_expressions

COLS = {"patient_id": {"type": "text", "pii_tag": "patient_id"}, "given_name": {"type": "text", "pii_tag": "name"},
        "birth_date": {"type": "date", "pii_tag": "birth_date"}, "city": {"type": "text", "pii_tag": "address"},
        "sex": {"type": "text", "pii_tag": None}}
MASKED = {"name", "national_id", "phone", "email", "address", "birth_date", "free_text"}


def test_masked_columns_removed_or_generalised():
    exprs, removed = select_expressions(COLS, list(COLS), MASKED | {"patient_id"}, quote_ident)
    assert removed == ["given_name", "city"]
    assert any("research_id" in e for e in exprs)
    assert any("extract(year" in e for e in exprs)
    assert 't."sex"' in exprs


def test_no_mask_keeps_everything():
    exprs, removed = select_expressions(COLS, list(COLS), set(), quote_ident)
    assert removed == [] and len(exprs) == len(COLS)


def test_cannot_filter_on_masked_column():
    assert not filter_allowed(COLS, "patient_id", {"patient_id"})
    assert filter_allowed(COLS, "sex", MASKED)


def test_quote_ident_escapes():
    assert quote_ident('a"b') == '"a""b"'


def test_context_defaults_fail_closed_values():
    s = Subject("u1", None, ["clinician"], [], org_id="ORG-X")
    ctx = context_settings({"purpose": "TREAT", "facility_ids": ["F001"], "max_confidentiality": "R"}, s)
    assert ctx["app.facility_ids"] == "F001" and ctx["app.payer_org"] == "*" and ctx["app.break_glass"] == "false"
    assert ctx["app.actor_ids"] == "u1,ORG-X"
    assert context_settings(None, s)["app.purpose"] == ""  # empty purpose -> row-level security shows nothing


def test_fhir_ids_round_trip():
    assert fhir.fid("ehr:ADM000001") == "ehr.ADM000001"
    assert fhir.unfid("ehr.ADM000001") == "ehr:ADM000001"


def test_patient_mapping_deidentified():
    row = {"patient_id": "P1", "research_id": "R1", "given_name": "Amina", "family_name": "Diallo", "national_id": "123",
           "birth_date": date(1980, 5, 1), "sex": "female", "phone": "+000 555 0001", "email": "a@example.org",
           "address_line": "1 Example Road", "city": "Northtown", "home_facility_id": "F001", "confidentiality": "N", "sensitivity": []}
    full = fhir.map_patient(row, set())
    assert full["id"] == "P1" and full["name"][0]["family"] == "Diallo" and full["birthDate"] == "1980-05-01"
    deid = fhir.map_patient(row, MASKED | {"patient_id"})
    assert deid["id"] == "R1" and "name" not in deid and "telecom" not in deid and "address" not in deid
    assert deid["birthDate"] == "1980"
    assert all(i["system"] != "urn:hdw:national-id" for i in deid["identifier"])


def test_date_prefixes():
    assert fhir.date_conditions(["ge2025-01-01", "lt2025-02-01"]) == [(">=", "2025-01-01"), ("<", "2025-02-01")]
    assert fhir.date_conditions(["2025-03-04"]) == [(">=", "2025-03-04"), ("<", "2025-03-05")]
