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


def test_encrypted_national_id_is_decrypted_only_when_not_masked():
    cols = {"national_id": {"type": "bytea", "pii_tag": "national_id"}, "sex": {"type": "text", "pii_tag": None}}
    exprs, removed = select_expressions(cols, list(cols), set(), quote_ident)
    assert exprs[0] == 'governance.reveal(t."national_id") AS "national_id"' and removed == []
    exprs, removed = select_expressions(cols, list(cols), MASKED, quote_ident)
    assert removed == ["national_id"] and exprs == ['t."sex"']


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
    row = {"patient_id": "P1", "research_id": "R1", "given_name": "Amina", "family_name": "Diallo", "national_id_text": "123",
           "birth_date": date(1980, 5, 1), "sex": "female", "phone": "+000 555 0001", "email": "a@example.org",
           "address_line": "1 Example Road", "city": "Northtown", "home_facility_id": "F001", "confidentiality": "N", "sensitivity": []}
    full = fhir.map_patient(row, set())
    assert full["id"] == "P1" and full["name"][0]["family"] == "Diallo" and full["birthDate"] == "1980-05-01"
    assert {"system": "urn:hdw:national-id", "value": "123"} in full["identifier"]
    deid = fhir.map_patient(row, MASKED | {"patient_id"})
    assert deid["id"] == "R1" and "name" not in deid and "telecom" not in deid and "address" not in deid
    assert deid["birthDate"] == "1980"
    assert all(i["system"] != "urn:hdw:national-id" for i in deid["identifier"])


def test_date_prefixes():
    assert fhir.date_conditions(["ge2025-01-01", "lt2025-02-01"]) == [(">=", "2025-01-01"), ("<", "2025-02-01")]
    assert fhir.date_conditions(["2025-03-04"]) == [(">=", "2025-03-04"), ("<", "2025-03-05")]


# Token rules: dev accepts local test tokens and Keycloak tokens; oidc accepts Keycloak tokens only. -----------
def _token_check(mode, token, key):
    import asyncio
    from types import SimpleNamespace

    from starlette.requests import Request

    from app.auth import Authenticator
    from app.config import Settings

    s = Settings(db_dsn="postgresql://unused", auth_mode=mode, dev_jwt_secret="unit-test-secret-long-enough-for-hs256-keys",
                 oidc_issuer="http://kc.test/realms/hdw")
    a = Authenticator(s)
    a.jwks = SimpleNamespace(get_signing_key_from_jwt=lambda _t: SimpleNamespace(key=key))  # no network
    req = Request({"type": "http", "headers": [(b"authorization", f"Bearer {token}".encode())]})
    return asyncio.run(a.subject(req))


def _tokens():
    import time

    import jwt
    from cryptography.hazmat.primitives.asymmetric import rsa

    now = int(time.time())
    body = {"aud": "hdw-api", "sub": "u1", "iat": now, "exp": now + 60, "realm_access": {"roles": ["partner"]},
            "scope": "user/*.rs", "org_id": "ORG-HIE1"}
    priv, other = rsa.generate_private_key(public_exponent=65537, key_size=2048), rsa.generate_private_key(public_exponent=65537, key_size=2048)
    dev = jwt.encode({**body, "iss": "hdw-dev"}, "unit-test-secret-long-enough-for-hs256-keys", algorithm="HS256")
    kc = jwt.encode({**body, "iss": "http://kc.test/realms/hdw"}, priv, algorithm="RS256")
    return dev, kc, priv.public_key(), other.public_key()


def test_dev_mode_accepts_test_and_keycloak_tokens():
    dev, kc, pub, _ = _tokens()
    assert _token_check("dev", dev, pub).org_id == "ORG-HIE1"
    assert _token_check("dev", kc, pub).roles == ["partner"]


def test_oidc_mode_refuses_test_tokens_and_wrong_keys():
    import pytest

    from app.errors import ApiError

    dev, kc, pub, other = _tokens()
    assert _token_check("oidc", kc, pub).scopes == ["user/*.rs"]
    with pytest.raises(ApiError):
        _token_check("oidc", dev, pub)
    with pytest.raises(ApiError):
        _token_check("dev", kc, other)


def test_scanned_document_text_only_when_free_text_visible():
    row = {"id": "SCAN-1", "kind": "scan", "patient_id": "P1", "research_id": "R1", "document_type": "referral_letter",
           "content_type": "application/pdf", "storage_uri": "s3://hdw-documents/originals/x.pdf", "size_bytes": 10,
           "sha256": "x", "page_count": 1, "created_at": None, "confidentiality": "N", "sensitivity": [],
           "ocr_text": "Referral text", "ocr_confidence": 91.5, "review_status": "needs_review"}
    full = fhir.map_document_reference(row, set())
    assert full["docStatus"] == "preliminary" and len(full["content"]) == 2
    deid = fhir.map_document_reference(row, MASKED | {"patient_id"})
    assert len(deid["content"]) == 1 and deid["subject"]["reference"] == "Patient/R1"
    rejected = fhir.map_document_reference({**row, "review_status": "rejected"}, set())
    assert rejected["docStatus"] == "entered-in-error" and len(rejected["content"]) == 1
