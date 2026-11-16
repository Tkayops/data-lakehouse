"""FHIR R4 facade over the warehouse: query definitions and row-to-resource mappers.
Mappers honour the policy's mask_tags; free-text notes are never exposed through FHIR."""
from dataclasses import dataclass
from datetime import date, datetime, timedelta
from decimal import Decimal
from typing import Callable

CONF = "http://terminology.hl7.org/CodeSystem/v3-Confidentiality"
ACTCODE = "http://terminology.hl7.org/CodeSystem/v3-ActCode"
ICD10 = "http://hl7.org/fhir/sid/icd-10"


def fid(value: str) -> str:
    """Warehouse IDs like 'ehr:ADM000001' contain ':', which FHIR ids do not allow. '.' is allowed and unused."""
    return value.replace(":", ".")


def unfid(value: str) -> str:
    return value.replace(".", ":")


def _iso(v):
    if isinstance(v, datetime):
        return v.isoformat()
    if isinstance(v, date):
        return v.isoformat()
    return v


def _num(v):
    return float(v) if isinstance(v, Decimal) else v


def meta(r) -> dict:
    sec = [{"system": CONF, "code": r["confidentiality"]}] if r.get("confidentiality") else []
    sec += [{"system": ACTCODE, "code": s} for s in (r.get("sensitivity") or [])]
    return {"security": sec} if sec else {}


def patient_ref(r, mask: set[str]) -> dict | None:
    pid = r.get("research_id") if "patient_id" in mask else r.get("patient_id")
    return {"reference": f"Patient/{fid(pid)}"} if pid else None


def _clean(d: dict) -> dict:
    return {k: v for k, v in d.items() if v not in (None, [], {}, "")}


# Mappers -----------------------------------------------------------------------------------------
def map_patient(r, mask):
    deid = "patient_id" in mask
    ids = ([{"system": "urn:hdw:research-id", "value": r["research_id"]}] if deid
           else [{"system": "urn:hdw:enterprise-patient-id", "value": r["patient_id"]}])
    if r.get("national_id") and "national_id" not in mask:
        ids.append({"system": "urn:hdw:national-id", "value": r["national_id"]})
    telecom = []
    if r.get("phone") and "phone" not in mask:
        telecom.append({"system": "phone", "value": r["phone"]})
    if r.get("email") and "email" not in mask:
        telecom.append({"system": "email", "value": r["email"]})
    bd = r.get("birth_date")
    return _clean({
        "resourceType": "Patient", "id": fid(r["research_id"] if deid else r["patient_id"]), "meta": meta(r),
        "identifier": ids,
        "name": None if "name" in mask else [_clean({"family": r.get("family_name"), "given": [r["given_name"]] if r.get("given_name") else None})],
        "telecom": telecom,
        "gender": r.get("sex"),
        "birthDate": (str(bd.year) if "birth_date" in mask else bd.isoformat()) if bd else None,
        "address": None if "address" in mask else [_clean({"line": [r["address_line"]] if r.get("address_line") else None, "city": r.get("city")})],
        "managingOrganization": {"reference": f"Organization/{r['home_facility_id']}"} if r.get("home_facility_id") else None,
    })


_ENC_STATUS = {"no-show": "cancelled"}
_CLASS = {"IMP": "inpatient encounter", "AMB": "ambulatory"}


def map_encounter(r, mask):
    status = _ENC_STATUS.get(r["status"], r["status"])
    return _clean({
        "resourceType": "Encounter", "id": fid(r["id"]), "meta": meta(r),
        "extension": [{"url": "urn:hdw:no-show", "valueBoolean": True}] if r["status"] == "no-show" else None,
        "status": status,
        "class": {"system": ACTCODE, "code": r["class"], "display": _CLASS[r["class"]]},
        "serviceType": {"text": r["department"]} if r.get("department") else None,
        "subject": patient_ref(r, mask),
        "participant": [{"individual": {"reference": f"Practitioner/{r['practitioner']}"}}] if r.get("practitioner") else None,
        "period": _clean({"start": _iso(r.get("period_start")), "end": _iso(r.get("period_end"))}),
        "hospitalization": {"dischargeDisposition": {"text": r["discharge_disposition"]}} if r.get("discharge_disposition") else None,
        "location": [{"location": {"display": r["location"]}}] if r.get("location") else None,
        "serviceProvider": {"reference": f"Organization/{r['facility_id']}"},
    })


def map_condition(r, mask):
    return _clean({
        "resourceType": "Condition", "id": fid(r["id"]), "meta": meta(r),
        "category": [{"coding": [{"system": "http://terminology.hl7.org/CodeSystem/condition-category", "code": "encounter-diagnosis"}]}],
        "code": {"coding": [_clean({"system": ICD10, "code": r["icd10_code"], "display": r.get("display")})]},
        "subject": patient_ref(r, mask),
        "encounter": {"reference": f"Encounter/{fid(r['encounter_id'])}"},
        "recordedDate": _iso(r.get("recorded_at")),
    })


def map_claim(r, mask):
    items = []
    for line in r.get("lines") or []:
        items.append(_clean({
            "sequence": line["line_no"],
            "productOrService": {"coding": [{"system": "urn:hdw:product", "code": line.get("product_id") or "unknown"}]},
            "diagnosisSequence": None,
            "servicedDate": line.get("service_date"),
            "quantity": {"value": _num(line.get("quantity"))},
            "net": {"value": _num(line.get("billed"))},
        }))
    return _clean({
        "resourceType": "Claim", "id": fid(r["claim_id"]), "meta": meta(r),
        "extension": [_clean({"url": "urn:hdw:adjudication-status", "valueCode": r["status"]}),
                      *([{"url": "urn:hdw:approved-amount", "valueDecimal": _num(r["total_approved"])}] if r.get("total_approved") is not None else [])],
        "status": "active",
        "type": {"coding": [{"system": "http://terminology.hl7.org/CodeSystem/claim-type",
                             "code": "institutional" if r.get("encounter_class") == "IMP" else "professional"}]},
        "use": "claim",
        "patient": patient_ref(r, mask),
        "created": _iso(r["submitted_at"]),
        "insurer": {"reference": f"Organization/{r['payer_org']}"},
        "provider": {"reference": f"Organization/{r['facility_id']}"},
        "priority": {"coding": [{"system": "http://terminology.hl7.org/CodeSystem/processpriority", "code": "normal"}]},
        "insurance": [{"sequence": 1, "focal": True, "coverage": {"reference": f"Coverage/{fid(r['coverage_id'])}"}}] if r.get("coverage_id") else None,
        "item": items,
        "total": {"value": _num(r["total_billed"])},
    })


_COV_STATUS = {"expired": "cancelled"}


def map_coverage(r, mask):
    return _clean({
        "resourceType": "Coverage", "id": fid(r["coverage_id"]),
        "status": _COV_STATUS.get(r["status"], r["status"]),
        "subscriberId": None if "national_id" in mask else r.get("member_number"),
        "beneficiary": patient_ref(r, mask),
        "period": _clean({"start": _iso(r.get("start_date")), "end": _iso(r.get("end_date"))}),
        "payor": [{"reference": f"Organization/{r['payer_org']}"}],
        "class": [{"type": {"coding": [{"system": "http://terminology.hl7.org/CodeSystem/coverage-class", "code": "plan"}]},
                   "value": r["plan_name"]}] if r.get("plan_name") else None,
    })


_INV_STATUS = {"paid": "balanced", "partially_paid": "issued", "void": "cancelled"}


def map_invoice(r, mask):
    return _clean({
        "resourceType": "Invoice", "id": fid(r["invoice_id"]),
        "status": _INV_STATUS.get(r["status"], r["status"]),
        "subject": patient_ref(r, mask),
        "recipient": {"identifier": {"system": "urn:hdw:customer", "value": r["customer_id"]}} if r.get("customer_id") else None,
        "issuer": {"reference": f"Organization/{r['facility_id']}"},
        "date": _iso(r["issued_at"]),
        "totalGross": {"value": _num(r["total"]), "currency": r["currency"]},
    })


# Query definitions -------------------------------------------------------------------------------
@dataclass
class FhirType:
    name: str
    sql: Callable[[dict], str]          # params -> FROM-clause subquery aliased as t (exposes id, patient_id)
    domains: Callable[[dict], list[str]]
    mapper: Callable
    params: dict[str, str]              # search parameter -> column on t
    date_param: tuple[str, str] | None  # (search parameter, column)


def _encounter_sql(p):
    cls = p.get("class")
    parts = []
    if cls in (None, "IMP"):
        parts.append("""SELECT a.encounter_id AS id, 'IMP' AS class, a.patient_id, a.facility_id, a.status,
                               a.admitted_at AS period_start, a.discharged_at AS period_end, a.ward AS location,
                               a.attending_provider_id AS practitioner, a.discharge_disposition, NULL::text AS department,
                               a.confidentiality, a.sensitivity
                          FROM clinical_inpatient.admission a""")
    if cls in (None, "AMB"):
        parts.append("""SELECT v.encounter_id, 'AMB', v.patient_id, v.facility_id, v.status,
                               coalesce(v.arrived_at, v.scheduled_at), NULL::timestamptz, NULL::text,
                               v.provider_id, NULL::text, v.department, v.confidentiality, v.sensitivity
                          FROM clinical_outpatient.visit v""")
    return "(" + " UNION ALL ".join(parts) + ")"


def _encounter_domains(p):
    return {"IMP": ["clinical_inpatient"], "AMB": ["clinical_outpatient"]}.get(p.get("class"), ["clinical_inpatient", "clinical_outpatient"])


def _condition_sql(p):
    return """(SELECT d.diagnosis_id AS id, d.encounter_id, a.patient_id, d.icd10_code, d.recorded_at, cs.display,
                      a.confidentiality, a.sensitivity
                 FROM clinical_inpatient.diagnosis d JOIN clinical_inpatient.admission a USING (encounter_id)
                 LEFT JOIN core.code_set cs ON cs.system = 'ICD-10' AND cs.code = d.icd10_code
               UNION ALL
               SELECT d.diagnosis_id, d.encounter_id, v.patient_id, d.icd10_code, d.recorded_at, cs.display,
                      v.confidentiality, v.sensitivity
                 FROM clinical_outpatient.diagnosis d JOIN clinical_outpatient.visit v USING (encounter_id)
                 LEFT JOIN core.code_set cs ON cs.system = 'ICD-10' AND cs.code = d.icd10_code)"""


FHIR_TYPES: dict[str, FhirType] = {
    "Patient": FhirType("Patient", lambda p: "(SELECT patient_id AS id, * FROM core.patient)", lambda p: ["core"], map_patient,
                        {"_id": "id"}, None),
    "Encounter": FhirType("Encounter", _encounter_sql, _encounter_domains, map_encounter,
                          {"_id": "id", "patient": "patient_id", "status": "status"}, ("date", "period_start")),
    "Condition": FhirType("Condition", _condition_sql, lambda p: ["clinical_inpatient", "clinical_outpatient"], map_condition,
                          {"_id": "id", "patient": "patient_id", "encounter": "encounter_id", "code": "icd10_code"}, ("recorded-date", "recorded_at")),
    "Claim": FhirType("Claim", lambda p: """(SELECT c.claim_id AS id, c.*, e.encounter_class,
                                                 (SELECT json_agg(json_build_object('line_no', l.line_no, 'product_id', l.product_id,
                                                         'service_date', l.service_date, 'quantity', l.quantity, 'billed', l.billed)
                                                         ORDER BY l.line_no)
                                                    FROM claims.claim_line l WHERE l.claim_id = c.claim_id) AS lines
                                            FROM claims.claim c LEFT JOIN core.encounter e USING (encounter_id))""",
                      lambda p: ["claims"], map_claim, {"_id": "id", "patient": "patient_id", "insurer": "payer_org", "status": "status"},
                      ("created", "submitted_at")),
    "Coverage": FhirType("Coverage", lambda p: "(SELECT coverage_id AS id, * FROM claims.coverage)", lambda p: ["claims"], map_coverage,
                         {"_id": "id", "patient": "patient_id", "payor": "payer_org", "status": "status"}, None),
    "Invoice": FhirType("Invoice", lambda p: "(SELECT invoice_id AS id, * FROM finance.invoice)", lambda p: ["finance"], map_invoice,
                        {"_id": "id", "patient": "patient_id", "status": "status"}, ("date", "issued_at")),
}

# Search parameters whose values are references or IDs that must be converted back from FHIR form.
ID_PARAMS = {"_id", "patient", "encounter"}


def date_conditions(values: list[str]) -> list[tuple[str, str]]:
    """FHIR date prefixes -> (operator, ISO value). eq on a date means that whole day."""
    out = []
    for v in values:
        prefix, val = (v[:2], v[2:]) if v[:2] in ("eq", "ne", "gt", "lt", "ge", "le") else ("eq", v)
        if prefix == "eq" and len(val) == 10:
            d = date.fromisoformat(val)
            out += [(">=", d.isoformat()), ("<", (d + timedelta(days=1)).isoformat())]
        elif prefix in ("gt", "lt", "ge", "le", "eq"):
            out.append(({"gt": ">", "lt": "<", "ge": ">=", "le": "<=", "eq": "="}[prefix], val))
        else:
            raise ValueError(f"unsupported date prefix {prefix}")
    return out


def capability_statement(base: str) -> dict:
    return {
        "resourceType": "CapabilityStatement", "status": "active", "date": "2026-11-06", "kind": "instance",
        "fhirVersion": "4.0.1", "format": ["json"],
        "implementation": {"description": "Health Data Warehouse FHIR facade", "url": base},
        "rest": [{
            "mode": "server",
            "security": {"description": "OAuth2 bearer tokens with SMART v2 scopes; X-Purpose-Of-Use header required.",
                         "service": [{"coding": [{"system": "http://terminology.hl7.org/CodeSystem/restful-security-service", "code": "SMART-on-FHIR"}]}]},
            "resource": [{
                "type": t.name, "interaction": [{"code": "read"}, {"code": "search-type"}],
                "searchParam": [{"name": n, "type": "token" if n not in ("patient", "encounter") else "reference"} for n in t.params]
                               + ([{"name": t.date_param[0], "type": "date"}] if t.date_param else [])
                               + ([{"name": "class", "type": "token"}] if t.name == "Encounter" else []),
            } for t in FHIR_TYPES.values()],
        }],
    }
