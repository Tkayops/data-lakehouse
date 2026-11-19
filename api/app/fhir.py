"""FHIR R4 facade over the warehouse: query definitions and row-to-resource mappers.
Mappers honour the policy's mask_tags; free-text notes are never exposed through FHIR."""
import base64
from dataclasses import dataclass
from datetime import date, datetime, timedelta
from decimal import Decimal
from typing import Callable

CONF = "http://terminology.hl7.org/CodeSystem/v3-Confidentiality"
ACTCODE = "http://terminology.hl7.org/CodeSystem/v3-ActCode"
ICD10 = "http://hl7.org/fhir/sid/icd-10"
LOINC = "http://loinc.org"
AFYA_ID_SYSTEM = "https://afya.health/id/afya"   # the Afya ID (migration 029): patient_id holds it
ATC = "http://www.whocc.no/atc"
UCUM = "http://unitsofmeasure.org"
SNOMED = "http://snomed.info/sct"
INTERP = "http://terminology.hl7.org/CodeSystem/v3-ObservationInterpretation"
OBS_CAT = "http://terminology.hl7.org/CodeSystem/observation-category"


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
           else [{"system": AFYA_ID_SYSTEM, "value": r["patient_id"]}])
    if r.get("national_id_text") and "national_id" not in mask:
        ids.append({"system": "urn:hdw:national-id", "value": r["national_id_text"]})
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


_PREAUTH_STATUS = {"approved": "approved", "partially_approved": "partial", "denied": "denied", "pending": "submitted"}


def map_claim(r, mask):
    if r.get("use") == "preauthorization":
        return _clean({
            "resourceType": "Claim", "id": fid(r["id"]), "meta": meta(r),
            "extension": [{"url": "urn:hdw:adjudication-status", "valueCode": _PREAUTH_STATUS[r["status"]]},
                          *([{"url": "urn:hdw:approved-amount", "valueDecimal": _num(r["total_approved"])}] if r.get("total_approved") is not None else []),
                          *([{"url": "urn:hdw:approver", "valueString": r["approver_name"]}] if r.get("approver_name") and "name" not in mask else [])],
            "status": "active",
            "type": {"coding": [{"system": "http://terminology.hl7.org/CodeSystem/claim-type", "code": "institutional"}]},
            "use": "preauthorization",
            "patient": patient_ref(r, mask),
            "created": _iso(r["submitted_at"]),
            "insurer": {"reference": f"Organization/{r['payer_org']}"},
            "provider": {"reference": f"Organization/{r['facility_id']}"},
            "priority": {"coding": [{"system": "http://terminology.hl7.org/CodeSystem/processpriority", "code": "normal"}]},
            "insurance": [{"sequence": 1, "focal": True, "coverage": {"reference": f"Coverage/{fid(r['coverage_id'])}"}}],
            "item": [{"sequence": 1,
                      "productOrService": _clean({"coding": [{"system": "urn:hdw:charge-category", "code": r["service_category"]}],
                                                  "text": None if "free_text" in mask else r.get("service_description")}),
                      "net": {"value": _num(r["total_billed"])}}],
            "total": {"value": _num(r["total_billed"])},
        })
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
        "resourceType": "Claim", "id": fid(r["id"]), "meta": meta(r),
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
        "subscriberId": None if "national_id" in mask else r.get("member_number_text"),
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


_SR_STATUS = {"completed": "completed", "cancelled": "revoked"}
_SR_CATEGORY = {"laboratory": ("108252007", "Laboratory procedure"), "imaging": ("363679005", "Imaging")}


def _labels_and_refs(r, mask):
    return {"meta": meta(r), "subject": patient_ref(r, mask),
            "encounter": {"reference": f"Encounter/{fid(r['encounter_id'])}"} if r.get("encounter_id") else None}


def map_service_request(r, mask):
    code, display = _SR_CATEGORY[r["category"]]
    return _clean({
        "resourceType": "ServiceRequest", "id": fid(r["id"]), **_labels_and_refs(r, mask),
        "status": _SR_STATUS[r["status"]], "intent": "order", "priority": r["priority"],
        "category": [{"coding": [{"system": SNOMED, "code": code, "display": display}]}],
        "code": {"coding": [_clean({"system": LOINC, "code": r["test_code"], "display": r.get("display")})]},
        "authoredOn": _iso(r["ordered_at"]),
        "requester": {"reference": f"Practitioner/{r['requester_provider_id']}"} if r.get("requester_provider_id") else None,
        "reasonCode": [{"coding": [{"system": ICD10, "code": r["reason_icd10"]}]}] if r.get("reason_icd10") else None,
    })


_PRESENCE = {"Positive": ("10828004", "Positive"), "Negative": ("260385009", "Negative")}
# FHIR R4 vital-sign profiles fix the primary code: pulse oximetry (59408-5) must also carry oxygen saturation, 2708-6.
_VITAL_CODINGS = {("vital-signs", "59408-5"): [{"system": LOINC, "code": "2708-6", "display": "Oxygen saturation in Arterial blood"}]}
_INTERP = {"N": "Normal", "H": "High", "L": "Low", "POS": "Positive", "NEG": "Negative"}


def _quantity(value, unit):
    q = {"value": _num(value)}
    if unit:
        q.update({"unit": unit, "system": UCUM, "code": unit})
    return q


def map_observation(r, mask):
    value = {}
    if r.get("value_num") is not None:
        value["valueQuantity"] = _quantity(r["value_num"], r.get("unit"))
    elif r.get("value_text") in _PRESENCE:
        code, display = _PRESENCE[r["value_text"]]
        value["valueCodeableConcept"] = {"coding": [{"system": SNOMED, "code": code, "display": display}], "text": r["value_text"]}
    ref = _clean({"low": _quantity(r["ref_low"], r.get("unit")) if r.get("ref_low") is not None else None,
                  "high": _quantity(r["ref_high"], r.get("unit")) if r.get("ref_high") is not None else None})
    return _clean({
        "resourceType": "Observation", "id": fid(r["id"]), **_labels_and_refs(r, mask),
        "basedOn": [{"reference": f"ServiceRequest/{fid(r['based_on'])}"}] if r.get("based_on") else None,
        "status": "final",
        "category": [{"coding": [{"system": OBS_CAT, "code": r["category"]}]}],
        "code": {"coding": _VITAL_CODINGS.get((r["category"], r["code"]), [])
                           + [_clean({"system": LOINC, "code": r["code"], "display": r.get("display")})]},
        "effectiveDateTime": _iso(r["effective_at"]),
        "issued": _iso(r["issued_at"]),
        **value,
        "interpretation": [{"coding": [{"system": INTERP, "code": r["interpretation"], "display": _INTERP[r["interpretation"]]}]}]
                          if r.get("interpretation") else None,
        "referenceRange": [ref] if ref else None,
    })


_REPORT_CAT = {"laboratory": ("LAB", "Laboratory"), "imaging": ("RAD", "Radiology")}


def map_diagnostic_report(r, mask):
    code, display = _REPORT_CAT[r["report_type"]]
    return _clean({
        "resourceType": "DiagnosticReport", "id": fid(r["id"]), **_labels_and_refs(r, mask),
        "basedOn": [{"reference": f"ServiceRequest/{fid(r['order_id'])}"}],
        "status": r["status"],
        "category": [{"coding": [{"system": "http://terminology.hl7.org/CodeSystem/v2-0074", "code": code, "display": display}]}],
        "code": {"coding": [_clean({"system": LOINC, "code": r["test_code"], "display": r.get("display")})]},
        "effectiveDateTime": _iso(r["ordered_at"]),
        "issued": _iso(r["issued_at"]),
        "performer": [{"display": r["section"]}],
        "result": [{"reference": f"Observation/{fid(x)}"} for x in (r.get("result_ids") or [])],
        "conclusion": None if "free_text" in mask else r.get("conclusion"),
    })


_DOC_TYPE = {"laboratory": ("11502-2", "Laboratory report"), "imaging": ("18748-4", "Diagnostic imaging study")}
# Scanned paper (migration 026): LOINC document types.
_SCAN_TYPE = {"lab_report": ("11502-2", "Laboratory report"), "imaging_report": ("18748-4", "Diagnostic imaging study"),
              "referral_letter": ("57133-1", "Referral note"), "discharge_letter": ("18842-5", "Discharge summary"),
              "consent_form": ("59284-0", "Consent Document"), "other": ("34133-9", "Summary of episode note")}
_SCAN_STATUS = {"auto": "final", "reviewed": "final", "needs_review": "preliminary", "rejected": "entered-in-error"}


def map_scanned_document(r, mask):
    """A scanned paper document: the original as an attachment, and its OCR text as a second, plain-text one when
    free text is not masked and the text was not rejected. Unreviewed low-confidence text is docStatus preliminary."""
    code, display = _SCAN_TYPE[r["document_type"]]
    content = [{"attachment": {"contentType": r["content_type"], "url": r["storage_uri"], "size": int(r["size_bytes"]),
                               "title": "Original scan"}}]
    if r.get("ocr_text") and "free_text" not in mask and r["review_status"] != "rejected":
        content.append({"attachment": {"contentType": "text/plain; charset=utf-8", "title": "Text read from the scan (OCR)",
                                       "data": base64.b64encode(r["ocr_text"].encode()).decode()}})
    return _clean({
        "resourceType": "DocumentReference", "id": fid(r["id"]), "meta": meta(r),
        "extension": [{"url": "urn:hdw:sha256", "valueString": r["sha256"]},
                      {"url": "urn:hdw:ocr-review-status", "valueCode": r["review_status"]}]
                     + ([{"url": "urn:hdw:ocr-confidence", "valueDecimal": float(r["ocr_confidence"])}]
                        if r.get("ocr_confidence") is not None else []),
        "status": "current", "docStatus": _SCAN_STATUS[r["review_status"]],
        "type": {"coding": [{"system": LOINC, "code": code, "display": display}]},
        "subject": patient_ref(r, mask),
        "date": _iso(r["created_at"]),
        "description": f"Scanned paper, {int(r['page_count'])} page(s)",
        "content": content,
    })


def map_document_reference(r, mask):
    if r.get("kind") == "scan":
        return map_scanned_document(r, mask)
    code, display = _DOC_TYPE[r["report_type"]]
    return _clean({
        "resourceType": "DocumentReference", "id": fid(r["id"]), "meta": meta(r),
        "extension": [{"url": "urn:hdw:ocr-status", "valueCode": r["ocr_status"]},
                      {"url": "urn:hdw:sha256", "valueString": r["sha256"]}],
        "status": "current", "docStatus": "final",
        "type": {"coding": [{"system": LOINC, "code": code, "display": display}]},
        "subject": patient_ref(r, mask),
        "date": _iso(r["created_at"]),
        "description": "Scanned copy" if r["doc_type"] == "scanned_report" else "Electronic copy",
        "content": [{"attachment": {"contentType": r["content_type"], "url": r["storage_uri"], "size": int(r["size_bytes"])}}],
        "context": _clean({"encounter": [{"reference": f"Encounter/{fid(r['encounter_id'])}"}] if r.get("encounter_id") else None,
                           "related": [{"reference": f"DiagnosticReport/{fid(r['report_id'])}"}]}),
    })


def map_procedure(r, mask):
    return _clean({
        "resourceType": "Procedure", "id": fid(r["id"]), **_labels_and_refs(r, mask),
        "extension": [{"url": "urn:hdw:anaesthesia", "valueString": r["anaesthesia"]}] if r.get("anaesthesia") else None,
        "status": "completed",
        "category": {"text": r["procedure_type"]},
        "code": {"coding": [{"system": "urn:hdw:procedure", "code": r["procedure_code"], "display": r["procedure_name"]}],
                 "text": r["procedure_name"]},
        "performedPeriod": {"start": _iso(r["performed_start"]), "end": _iso(r["performed_end"])},
        "performer": [{"actor": {"reference": f"Practitioner/{r['surgeon_provider_id']}"}}] if r.get("surgeon_provider_id") else None,
        "location": {"display": r["theatre"]} if r.get("theatre") else None,
        "outcome": {"text": r["outcome"]},
    })


def map_medication(r, mask):
    ingredients = [{"itemCodeableConcept": {"text": g["ingredient"]}, "isActive": True,
                    "strength": {"numerator": {"value": _num(g["strength_value"]), "unit": g["strength_unit"]},
                                 "denominator": {"value": 1, "unit": r["dose_form"]}}}
                   for g in (r.get("ingredients") or [])]
    return _clean({
        "resourceType": "Medication", "id": fid(r["id"]),
        "code": {"coding": [{"system": ATC, "code": r["atc_code"]}] if r.get("atc_code") else None, "text": r["name"]},
        "form": {"text": r["dose_form"]},
        "ingredient": ingredients,
        "extension": [{"url": "urn:hdw:route", "valueString": r["route"]}] if r.get("route") else None,
    })


def map_medication_request(r, mask):
    days = r.get("duration_days")
    return _clean({
        "resourceType": "MedicationRequest", "id": fid(r["id"]), **_labels_and_refs(r, mask),
        "status": r["status"], "intent": "order",
        "medicationReference": {"reference": f"Medication/{fid(r['product_id'])}", "display": r.get("medicine")},
        "authoredOn": _iso(r["prescribed_at"]),
        "requester": {"reference": f"Practitioner/{r['prescriber_provider_id']}"} if r.get("prescriber_provider_id") else None,
        "reasonCode": [{"coding": [{"system": ICD10, "code": r["reason_icd10"]}]}] if r.get("reason_icd10") else None,
        "dosageInstruction": [{"text": r["dosage_text"]}],
        "dispenseRequest": _clean({"quantity": {"value": _num(r["quantity"])},
                                   "expectedSupplyDuration": {"value": days, "unit": "days", "system": UCUM, "code": "d"} if days else None}),
    })


_DISPENSE_STATUS = {"completed": "completed", "partial": "completed", "not_dispensed": "declined"}


def map_medication_dispense(r, mask):
    declined = r["status"] == "not_dispensed"
    return _clean({
        "resourceType": "MedicationDispense", "id": fid(r["id"]), "meta": meta(r),
        "extension": [{"url": "urn:hdw:partial-fill", "valueBoolean": True}] if r["status"] == "partial" else None,
        "status": _DISPENSE_STATUS[r["status"]],
        "statusReasonCodeableConcept": {"text": "Out of stock"} if declined else None,
        "medicationReference": {"reference": f"Medication/{fid(r['product_id'])}"},
        "subject": patient_ref(r, mask),
        "context": {"reference": f"Encounter/{fid(r['encounter_id'])}"} if r.get("encounter_id") else None,
        "authorizingPrescription": [{"reference": f"MedicationRequest/{fid(r['prescription_id'])}"}],
        "quantity": {"value": _num(r["quantity"])},
        "whenHandedOver": None if declined else _iso(r["dispensed_at"]),
    })


def map_charge_item(r, mask):
    return _clean({
        "resourceType": "ChargeItem", "id": fid(r["id"]),
        "status": "billed",
        "code": {"coding": [{"system": "urn:hdw:charge-category", "code": r["category"]}], "text": r["description"]},
        "subject": patient_ref(r, mask),
        "context": {"reference": f"Encounter/{fid(r['encounter_id'])}"} if r.get("encounter_id") else None,
        "occurrenceDateTime": _iso(r["service_date"]),
        "quantity": {"value": _num(r["quantity"])},
        "priceOverride": {"value": _num(r["amount"]), "currency": r.get("currency") or "USD"},
        "performingOrganization": {"reference": f"Organization/{r['facility_id']}"},
        "productCodeableConcept": {"coding": [{"system": "urn:hdw:product", "code": r["product_id"]}]} if r.get("product_id") else None,
        "supportingInformation": [{"reference": f"Invoice/{fid(r['invoice_id'])}"}],
    })


_DEVICE_STATUS = {"in_service": "active", "under_repair": "inactive", "retired": "inactive"}


def map_device(r, mask):
    return _clean({
        "resourceType": "Device", "id": fid(r["id"]),
        "extension": [_clean({"url": "urn:hdw:risk-class", "valueString": r.get("risk_class")}),
                      {"url": "urn:hdw:asset-status", "valueCode": r["status"]},
                      *([{"url": "urn:hdw:next-service-due", "valueDate": _iso(r["next_service_due"])}] if r.get("next_service_due") else [])],
        "status": _DEVICE_STATUS[r["status"]],
        "manufacturer": r.get("manufacturer"),
        "deviceName": [{"name": r["name"], "type": "user-friendly-name"}],
        "modelNumber": r.get("model"),
        "serialNumber": r.get("serial_number"),
        "type": {"text": r["device_type"]},
        "owner": {"reference": f"Organization/{r['facility_id']}"},
        "location": {"display": r["location"]} if r.get("location") else None,
    })


def map_location(r, mask):
    return _clean({
        "resourceType": "Location", "id": fid(r["id"]),
        "extension": [{"url": "urn:hdw:beds", "valueInteger": int(r["beds"])}],
        "status": "active", "mode": "instance", "name": r["ward"],
        "type": [{"text": r["ward_type"]}],
        "physicalType": {"coding": [{"system": "http://terminology.hl7.org/CodeSystem/location-physical-type", "code": "wa", "display": "Ward"}]},
        "managingOrganization": {"reference": f"Organization/{r['facility_id']}"},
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
    choice: tuple[str, tuple[str, ...]] | None = None  # (search parameter, allowed values) read by sql and domains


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
        # Every branch names its columns: when only one branch runs, its names are the result's names.
        parts.append("""SELECT v.encounter_id AS id, 'AMB' AS class, v.patient_id, v.facility_id, v.status,
                               coalesce(v.arrived_at, v.scheduled_at) AS period_start, NULL::timestamptz AS period_end,
                               NULL::text AS location, v.provider_id AS practitioner, NULL::text AS discharge_disposition,
                               v.department, v.confidentiality, v.sensitivity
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


def _claim_sql(p):
    """Claims (use = claim) and pre-authorisations (use = preauthorization) in one shape."""
    return """(SELECT c.claim_id AS id, 'claim' AS use, c.patient_id, c.coverage_id, c.payer_org, c.encounter_id, c.facility_id,
                      c.submitted_at, c.status, c.total_billed, c.total_approved, c.confidentiality, c.sensitivity,
                      e.encounter_class, NULL::text AS service_category, NULL::text AS service_description,
                      NULL::text AS approver_name,
                      (SELECT json_agg(json_build_object('line_no', l.line_no, 'product_id', l.product_id,
                              'service_date', l.service_date, 'quantity', l.quantity, 'billed', l.billed) ORDER BY l.line_no)
                         FROM claims.claim_line l WHERE l.claim_id = c.claim_id) AS lines
                 FROM claims.claim c LEFT JOIN core.encounter e USING (encounter_id)
               UNION ALL
               SELECT a.preauth_id, 'preauthorization', a.patient_id, a.coverage_id, a.payer_org, a.encounter_id, a.facility_id,
                      a.requested_at, a.status, a.requested_amount, a.approved_amount, 'N'::char(1), '{}'::text[],
                      'IMP', a.service_category, a.service_description, a.approver_name, NULL::json
                 FROM claims.preauthorization a)"""


def _observation_sql(p):
    cat = p.get("category")
    parts = []
    if cat in (None, "laboratory"):
        parts.append("""SELECT r.result_id AS id, 'laboratory' AS category, s.patient_id, s.encounter_id, r.test_code AS code,
                               td.display, r.value_num, r.value_text, r.unit, r.ref_low, r.ref_high, r.interpretation,
                               s.ordered_at AS effective_at, r.resulted_at AS issued_at, s.order_id AS based_on,
                               s.confidentiality, s.sensitivity
                          FROM diagnostics.lab_result r
                          JOIN diagnostics.service_request s USING (order_id)
                          JOIN diagnostics.test_definition td ON td.test_code = r.test_code""")
    if cat in (None, "vital-signs"):
        parts.append("""SELECT o.observation_id AS id, 'vital-signs' AS category, a.patient_id, o.encounter_id,
                               o.loinc_code AS code, cs.display, o.value_num, NULL::text AS value_text, o.unit,
                               NULL::numeric AS ref_low, NULL::numeric AS ref_high, NULL::text AS interpretation,
                               o.observed_at AS effective_at, o.observed_at AS issued_at, NULL::text AS based_on,
                               a.confidentiality, a.sensitivity
                          FROM clinical_inpatient.observation o
                          JOIN clinical_inpatient.admission a USING (encounter_id)
                          LEFT JOIN core.code_set cs ON cs.system = 'LOINC' AND cs.code = o.loinc_code
                         -- FHIR R4 vital signs need blood pressure as the 85354-9 panel with systolic and diastolic
                         -- components; the source records systolic only, so it stays in the dataset API.
                         WHERE o.loinc_code <> '8480-6'""")
    return "(" + " UNION ALL ".join(parts) + ")"


def _observation_domains(p):
    return {"laboratory": ["diagnostics"], "vital-signs": ["clinical_inpatient"]}.get(p.get("category"), ["diagnostics", "clinical_inpatient"])


_SERVICE_REQUEST_SQL = """(SELECT s.order_id AS id, s.*, td.display, td.category
                             FROM diagnostics.service_request s JOIN diagnostics.test_definition td USING (test_code))"""
_DIAGNOSTIC_REPORT_SQL = """(SELECT r.report_id AS id, r.*, s.test_code, s.ordered_at, td.display,
                                    (SELECT array_agg(l.result_id ORDER BY l.result_id) FROM diagnostics.lab_result l
                                      WHERE l.order_id = r.order_id) AS result_ids
                               FROM diagnostics.diagnostic_report r
                               JOIN diagnostics.service_request s USING (order_id)
                               JOIN diagnostics.test_definition td ON td.test_code = s.test_code)"""
_DOCUMENT_SQL = """(SELECT d.document_id AS id, 'report' AS kind, d.patient_id, r.encounter_id, d.report_id, r.report_type,
                           d.doc_type, d.content_type, d.storage_uri, d.sha256, d.size_bytes, d.ocr_status, d.created_at,
                           d.loaded_at, r.confidentiality, r.sensitivity, NULL::text AS document_type, NULL::integer AS page_count,
                           NULL::text AS ocr_text, NULL::numeric AS ocr_confidence, NULL::text AS review_status
                      FROM diagnostics.document d JOIN diagnostics.diagnostic_report r USING (report_id)
                    UNION ALL
                    SELECT s.document_id, 'scan', s.patient_id, NULL, NULL, NULL, 'scanned_paper', s.content_type, s.storage_uri,
                           s.sha256, s.size_bytes, NULL, s.received_at, s.loaded_at, s.confidentiality, s.sensitivity,
                           s.document_type, s.page_count, s.ocr_text, s.ocr_confidence, s.review_status
                      FROM diagnostics.scanned_document s)"""
_PROCEDURE_SQL = """(SELECT p.procedure_id AS id, p.*, a.confidentiality, a.sensitivity
                       FROM clinical_inpatient.procedure p JOIN clinical_inpatient.admission a USING (encounter_id))"""
_MEDICATION_SQL = """(SELECT m.product_id AS id, NULL::text AS patient_id, m.dose_form, m.route, pr.name, pr.atc_code,
                             (SELECT json_agg(json_build_object('ingredient', i.ingredient, 'strength_value', i.strength_value,
                                     'strength_unit', i.strength_unit) ORDER BY i.ingredient)
                                FROM pharmacy.medication_ingredient i WHERE i.product_id = m.product_id) AS ingredients
                        FROM pharmacy.medication m JOIN core.product pr USING (product_id))"""
_MEDICATION_REQUEST_SQL = """(SELECT q.prescription_id AS id, q.*, pr.name AS medicine
                                FROM pharmacy.medication_request q JOIN core.product pr USING (product_id))"""
_MEDICATION_DISPENSE_SQL = """(SELECT d.dispense_id AS id, d.*, q.patient_id, q.encounter_id, q.confidentiality, q.sensitivity
                                 FROM pharmacy.medication_dispense d JOIN pharmacy.medication_request q USING (prescription_id))"""
_CHARGE_ITEM_SQL = """(SELECT c.charge_id AS id, c.*, i.currency
                         FROM finance.charge_item c JOIN finance.invoice i USING (invoice_id))"""
_DEVICE_SQL = """(SELECT a.asset_id AS id, NULL::text AS patient_id, a.*
                    FROM operations.asset a WHERE a.asset_class = 'medical_device')"""
_LOCATION_SQL = """(SELECT w.facility_id || '-' || w.ward AS id, NULL::text AS patient_id, w.*
                      FROM operations.ward w)"""


# Readmission risk (pilot week 3) ------------------------------------------------------------------------------
_RISK_SQL = """(SELECT r.assessment_id AS id, r.*, a.confidentiality, a.sensitivity
                  FROM serving.risk_assessment r JOIN clinical_inpatient.admission a ON a.encounter_id = r.encounter_id)"""
RISK_PROBABILITY = "http://terminology.hl7.org/CodeSystem/risk-probability"


def map_risk_assessment(r, mask):
    approved = r["model_approved"]
    return _clean({
        "resourceType": "RiskAssessment", "id": fid(r["id"]), **_labels_and_refs(r, mask),
        "status": "final" if approved else "preliminary",
        "method": {"text": f"{r['model_name']} version {r['model_version']}"},
        "code": {"text": "30-day readmission risk at discharge"},
        "occurrenceDateTime": _iso(r["created_at"]),
        "prediction": [{
            "outcome": {"text": "Unplanned readmission within 30 days of discharge"},
            "probabilityDecimal": float(round(r["score"], 4)),
            "qualitativeRisk": {"coding": [{"system": RISK_PROBABILITY, "code": "high" if r["flagged"] else "low"}],
                                "text": f"{'At or above' if r['flagged'] else 'Below'} the follow-up threshold "
                                        f"{float(r['threshold']):.3f}"},
        }],
        "note": [{"text": "Model version not approved for use: test result only, not for care decisions."}] if not approved else None,
    })


FHIR_TYPES: dict[str, FhirType] = {
    "Patient": FhirType("Patient", lambda p: "(SELECT patient_id AS id, *, governance.reveal(national_id) AS national_id_text FROM core.patient)", lambda p: ["core"], map_patient,
                        {"_id": "id"}, None),
    "Encounter": FhirType("Encounter", _encounter_sql, _encounter_domains, map_encounter,
                          {"_id": "id", "patient": "patient_id", "status": "status"}, ("date", "period_start"),
                          ("class", ("IMP", "AMB"))),
    "Condition": FhirType("Condition", _condition_sql, lambda p: ["clinical_inpatient", "clinical_outpatient"], map_condition,
                          {"_id": "id", "patient": "patient_id", "encounter": "encounter_id", "code": "icd10_code"}, ("recorded-date", "recorded_at")),
    "Claim": FhirType("Claim", _claim_sql, lambda p: ["claims"], map_claim,
                      {"_id": "id", "patient": "patient_id", "insurer": "payer_org", "status": "status", "use": "use"},
                      ("created", "submitted_at")),
    "Coverage": FhirType("Coverage", lambda p: "(SELECT coverage_id AS id, *, governance.reveal(member_number) AS member_number_text FROM claims.coverage)", lambda p: ["claims"], map_coverage,
                         {"_id": "id", "patient": "patient_id", "payor": "payer_org", "status": "status"}, None),
    "Invoice": FhirType("Invoice", lambda p: "(SELECT invoice_id AS id, * FROM finance.invoice)", lambda p: ["finance"], map_invoice,
                        {"_id": "id", "patient": "patient_id", "status": "status"}, ("date", "issued_at")),
    "ChargeItem": FhirType("ChargeItem", lambda p: _CHARGE_ITEM_SQL, lambda p: ["finance"], map_charge_item,
                           {"_id": "id", "patient": "patient_id", "encounter": "encounter_id", "code": "category"},
                           ("entered-date", "service_date")),
    "ServiceRequest": FhirType("ServiceRequest", lambda p: _SERVICE_REQUEST_SQL, lambda p: ["diagnostics"], map_service_request,
                               {"_id": "id", "patient": "patient_id", "encounter": "encounter_id", "status": "status", "code": "test_code"},
                               ("authored", "ordered_at")),
    "Observation": FhirType("Observation", _observation_sql, _observation_domains, map_observation,
                            {"_id": "id", "patient": "patient_id", "encounter": "encounter_id", "code": "code"},
                            ("date", "effective_at"), ("category", ("laboratory", "vital-signs"))),
    "DiagnosticReport": FhirType("DiagnosticReport", lambda p: _DIAGNOSTIC_REPORT_SQL, lambda p: ["diagnostics"], map_diagnostic_report,
                                 {"_id": "id", "patient": "patient_id", "encounter": "encounter_id", "status": "status", "code": "test_code"},
                                 ("issued", "issued_at")),
    "DocumentReference": FhirType("DocumentReference", lambda p: _DOCUMENT_SQL, lambda p: ["diagnostics"], map_document_reference,
                                  {"_id": "id", "patient": "patient_id", "encounter": "encounter_id"}, ("date", "created_at")),
    "RiskAssessment": FhirType("RiskAssessment", lambda p: _RISK_SQL, lambda p: ["clinical_inpatient"], map_risk_assessment,
                               {"_id": "id", "patient": "patient_id", "encounter": "encounter_id"}, ("date", "created_at")),
    "Procedure": FhirType("Procedure", lambda p: _PROCEDURE_SQL, lambda p: ["clinical_inpatient"], map_procedure,
                          {"_id": "id", "patient": "patient_id", "encounter": "encounter_id", "code": "procedure_code"},
                          ("date", "performed_start")),
    "Medication": FhirType("Medication", lambda p: _MEDICATION_SQL, lambda p: ["pharmacy"], map_medication,
                           {"_id": "id", "code": "atc_code"}, None),
    "MedicationRequest": FhirType("MedicationRequest", lambda p: _MEDICATION_REQUEST_SQL, lambda p: ["pharmacy"], map_medication_request,
                                  {"_id": "id", "patient": "patient_id", "encounter": "encounter_id", "status": "status",
                                   "medication": "product_id"}, ("authoredon", "prescribed_at")),
    "MedicationDispense": FhirType("MedicationDispense", lambda p: _MEDICATION_DISPENSE_SQL, lambda p: ["pharmacy"], map_medication_dispense,
                                   {"_id": "id", "patient": "patient_id", "status": "status", "medication": "product_id",
                                    "prescription": "prescription_id"}, ("whenhandedover", "dispensed_at")),
    "Device": FhirType("Device", lambda p: _DEVICE_SQL, lambda p: ["operations"], map_device,
                       {"_id": "id", "organization": "facility_id", "type": "device_type", "status": "status"}, None),
    "Location": FhirType("Location", lambda p: _LOCATION_SQL, lambda p: ["operations"], map_location,
                         {"_id": "id", "organization": "facility_id", "name": "ward"}, None),
}

# Search parameters whose values are references or IDs that must be converted back from FHIR form.
ID_PARAMS = {"_id", "patient", "encounter", "medication", "prescription"}
REF_PREFIX = {"patient": "Patient", "encounter": "Encounter", "medication": "Medication", "prescription": "MedicationRequest"}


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


# Clinical notes as DocumentReference (phase 3) ----------------------------------------------------------
# Notes are found with the standard `_content` search parameter and read by their id. Their ids start with the
# note kind, so they never clash with the copies of records in diagnostics.document.
NOTE_KINDS = {  # note_type -> (id prefix, policy domain, LOINC document type or None)
    "discharge_summary": ("discharge-summary", "clinical_inpatient", ("18842-5", "Discharge summary")),
    "admission_note": ("admission-note", "clinical_inpatient", ("34117-2", "History and physical note")),
    "visit_note": ("visit-note", "clinical_outpatient", ("11506-3", "Progress note")),
    "diagnostic_report": ("diagnostic-report", "diagnostics", None),
}
_NOTE_PREFIX = {prefix: kind for kind, (prefix, _, _) in NOTE_KINDS.items()}


def note_kind(fhir_id: str) -> str | None:
    """The note type of a DocumentReference id, or None when it is not a note."""
    return _NOTE_PREFIX.get(fhir_id.split(".", 1)[0])


def note_id(fhir_id: str) -> str:
    """FHIR id -> search.clinical_note.note_id: the prefix stays, the source id gets its ':' back."""
    prefix, rest = fhir_id.split(".", 1)
    return f"{prefix}.{unfid(rest)}"


def map_note(r, mask):
    import base64

    kind = NOTE_KINDS[r["note_type"]]
    doc_type = ({"coding": [{"system": LOINC, "code": kind[2][0], "display": kind[2][1]}]} if kind[2]
                else {"text": "Diagnostic report conclusion"})
    return _clean({
        "resourceType": "DocumentReference", "id": fid(r["note_id"]),
        "status": "current", "docStatus": "final",
        "type": doc_type,
        "category": [{"text": "Clinical note"}],
        "subject": patient_ref(r, mask),
        "date": _iso(r["written_at"]),
        "custodian": {"reference": f"Organization/{r['facility_id']}"} if r.get("facility_id") else None,
        "content": [{"attachment": {"contentType": "text/plain; charset=utf-8",
                                    "data": base64.b64encode(r["body"].encode()).decode(),
                                    "title": kind[2][1] if kind[2] else "Diagnostic report conclusion"}}],
        "context": _clean({"encounter": [{"reference": f"Encounter/{fid(r['encounter_id'])}"}] if r.get("encounter_id") else None}),
    })


def capability_statement(base: str) -> dict:
    return {
        "resourceType": "CapabilityStatement", "status": "active", "date": "2026-11-16", "kind": "instance",
        "fhirVersion": "4.0.1", "format": ["json"],
        "implementation": {"description": "Data Lakehouse FHIR facade", "url": base},
        "rest": [{
            "mode": "server",
            "security": {"description": "OAuth2 bearer tokens with SMART v2 scopes; X-Purpose-Of-Use header required.",
                         "service": [{"coding": [{"system": "http://terminology.hl7.org/CodeSystem/restful-security-service", "code": "SMART-on-FHIR"}]}]},
            # FHIR Bulk Data: system level and the Patient compartment (async; partners and data scientists only).
            "operation": [{"name": "export", "definition": "http://hl7.org/fhir/uv/bulkdata/OperationDefinition/export"}],
            "resource": [{
                "type": t.name, "interaction": [{"code": "read"}, {"code": "search-type"}],
                "searchParam": [{"name": n, "type": "reference" if n in REF_PREFIX or n == "organization" else "token"} for n in t.params]
                               + ([{"name": t.date_param[0], "type": "date"}] if t.date_param else [])
                               + ([{"name": t.choice[0], "type": "token"}] if t.choice else [])
                               + ([{"name": "_content", "type": "string",
                                    "documentation": "Words in clinical notes (discharge summaries, admission and visit notes, report conclusions)"}]
                                  if t.name == "DocumentReference" else []),
                **({"operation": [{"name": "export", "definition": "http://hl7.org/fhir/uv/bulkdata/OperationDefinition/patient-export"}]}
                   if t.name == "Patient" else {}),
            } for t in FHIR_TYPES.values()],
        }],
    }
