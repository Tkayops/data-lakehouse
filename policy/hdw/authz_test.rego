# Unit tests for hdw.authz. Run: opa test -v policy/
package hdw.authz_test

import data.hdw.authz

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# Fixed clock for every test: 2026-06-15T12:00:00Z.
now_ns := 1781524800000000000

decide(inp) := d if {
	d := authz.decision with input as inp with time.now_ns as now_ns
}

clinician := {
	"id": "u-clin",
	"roles": ["clinician"],
	"scopes": ["user/*.rs"],
	"facility_ids": ["F001"],
	"clearance": "R",
	"sensitivity": [],
	"org_id": null,
}

claims_officer := {
	"id": "u-claims",
	"roles": ["claims_officer"],
	"scopes": ["hdw/*.read"],
	"facility_ids": [],
	"clearance": "R",
	"sensitivity": [],
	"org_id": null,
}

finance_analyst := {
	"id": "u-fin",
	"roles": ["finance_analyst"],
	"scopes": ["hdw/*.read"],
	"facility_ids": [],
	"clearance": "N",
	"sensitivity": [],
	"org_id": null,
}

data_scientist := {
	"id": "u-ds",
	"roles": ["data_scientist"],
	"scopes": ["hdw/*.read"],
	"facility_ids": [],
	"clearance": "N",
	"sensitivity": [],
	"org_id": null,
}

partner := {
	"id": "u-partner",
	"roles": ["partner"],
	"scopes": ["hdw/*.read", "user/*.rs"],
	"facility_ids": [],
	"clearance": "N",
	"sensitivity": [],
	"org_id": "ORG-HIE1",
}

auditor := {
	"id": "u-aud",
	"roles": ["auditor"],
	"scopes": ["hdw/audit.read"],
	"facility_ids": [],
	"clearance": "N",
	"sensitivity": [],
	"org_id": null,
}

encounter := {"kind": "fhir", "type": "Encounter", "domains": ["clinical_inpatient"]}

encounter_p1 := object.union(encounter, {"patient": "P000001"})

dataset(domains) := {"kind": "dataset", "type": "x.y", "domains": domains}

aggregate(domains) := {"kind": "aggregate", "type": "mart.kpi", "domains": domains}

audit_res := {"kind": "audit", "type": "audit.audit_event", "domains": ["audit"]}

req(subject, purpose, resource) := {
	"subject": subject,
	"action": "read",
	"purpose": purpose,
	"resource": resource,
}

search(subject, purpose, resource) := object.union(req(subject, purpose, resource), {"action": "search"})

with_consents(r, consents) := object.union(r, {"consents": consents})

consent(type, purpose, actor, start, end) := {
	"status": "active",
	"provision": {"type": type, "purpose": purpose, "actor": actor},
	"period": {"start": start, "end": end},
}

coded_tags := ["free_text", "phone", "email", "address"]

masked_tags := ["name", "national_id", "phone", "email", "address", "birth_date", "free_text"]

decision_keys := {"allow", "level", "reasons", "mask_tags", "row_filter", "alerts"}

row_filter_keys := {
	"purpose", "facility_ids", "payer_org", "max_confidentiality",
	"sensitivity", "consent_permit_org", "break_glass",
}

# A denial with exactly the contract's deny shape and at least one string reason.
denied(d) if {
	object.keys(d) == decision_keys
	d.allow == false
	d.level == "none"
	d.mask_tags == []
	d.row_filter == null
	d.alerts == []
	count(d.reasons) > 0
	every r in d.reasons {
		is_string(r)
		r != ""
	}
}

allowed(d, level) if {
	object.keys(d) == decision_keys
	d.allow == true
	d.level == level
	object.keys(d.row_filter) == row_filter_keys
	count(d.reasons) > 0
	every r in d.reasons {
		is_string(r)
	}
}

has_reason(d, prefix) if {
	some r in d.reasons
	startswith(r, prefix)
}

# ---------------------------------------------------------------------------
# Contract example and clinician basics
# ---------------------------------------------------------------------------

test_contract_example_input_gives_contract_example_output if {
	inp := {
		"subject": {
			"id": "u-123", "roles": ["clinician"], "scopes": ["user/*.rs"],
			"facility_ids": ["F001"], "clearance": "R", "sensitivity": [], "org_id": null,
		},
		"action": "read",
		"purpose": "TREAT",
		"resource": {
			"kind": "fhir", "type": "Encounter", "domains": ["clinical_inpatient"],
			"patient": "P000001", "labels": {"confidentiality": "N", "sensitivity": []},
		},
		"consents": [{
			"status": "active",
			"provision": {"type": "deny", "purpose": ["HRESCH"], "actor": []},
			"period": {"start": "2025-01-01", "end": null},
		}],
	}
	d := decide(inp)
	d == {
		"allow": true,
		"level": "care_team",
		"reasons": ["role clinician grants care_team on clinical_inpatient for TREAT"],
		"mask_tags": [],
		"row_filter": {
			"purpose": "TREAT",
			"facility_ids": ["F001"],
			"payer_org": null,
			"max_confidentiality": "R",
			"sensitivity": [],
			"consent_permit_org": null,
			"break_glass": false,
		},
		"alerts": [],
	}
}

test_clinician_treat_read_encounter_allows_care_team_with_facility_filter if {
	d := decide(req(clinician, "TREAT", encounter))
	allowed(d, "care_team")
	d.mask_tags == []
	d.alerts == []
	d.row_filter.facility_ids == ["F001"]
	d.row_filter.purpose == "TREAT"
	d.row_filter.payer_org == null
	d.row_filter.consent_permit_org == null
	d.row_filter.break_glass == false
	d.reasons == ["role clinician grants care_team on clinical_inpatient for TREAT"]
}

test_clinician_missing_fhir_scope_denied if {
	d := decide(req(object.union(clinician, {"scopes": ["openid", "hdw/*.read"]}), "TREAT", encounter))
	denied(d)
	has_reason(d, "scope missing: read of FHIR Encounter")
}

test_clinician_no_scopes_at_all_denied if {
	d := decide(req(object.remove(clinician, ["scopes"]), "TREAT", encounter))
	denied(d)
	has_reason(d, "scope missing:")
}

test_clinician_payment_purpose_denied if {
	d := decide(req(clinician, "HPAYMT", encounter))
	denied(d)
	d.reasons == ["purpose not permitted: none of the subject's roles (clinician) allows purpose HPAYMT"]
}

test_clinician_without_facility_ids_denied if {
	d := decide(req(object.union(clinician, {"facility_ids": []}), "TREAT", encounter))
	denied(d)
	has_reason(d, "facility missing:")
}

test_clinician_with_facility_ids_absent_denied if {
	d := decide(req(object.remove(clinician, ["facility_ids"]), "TREAT", encounter))
	denied(d)
	has_reason(d, "facility missing:")
}

test_clinician_no_access_to_claims if {
	d := decide(req(clinician, "TREAT", dataset(["claims"])))
	denied(d)
	has_reason(d, "no access: no role of the subject grants access to domain claims for purpose TREAT")
}

test_independent_failures_are_all_reported if {
	subject := object.union(clinician, {"scopes": [], "facility_ids": []})
	d := decide(req(subject, "TREAT", encounter))
	denied(d)
	has_reason(d, "scope missing:")
	has_reason(d, "facility missing:")
}

# ---------------------------------------------------------------------------
# Consent and break-glass
# ---------------------------------------------------------------------------

test_active_deny_consent_denies if {
	r := with_consents(req(clinician, "TREAT", encounter_p1), [consent("deny", [], [], "2025-01-01", null)])
	d := decide(r)
	denied(d)
	has_reason(d, "consent denied: an active deny consent for patient P000001 covers purpose TREAT")
}

test_active_deny_consent_with_etreat_breaks_glass if {
	r := with_consents(req(clinician, "ETREAT", encounter_p1), [consent("deny", [], [], "2025-01-01", null)])
	d := decide(r)
	allowed(d, "care_team")
	d.alerts == ["break_glass"]
	d.row_filter.break_glass == true
	d.row_filter.purpose == "ETREAT"
	d.row_filter.facility_ids == ["F001"]
	has_reason(d, "role clinician grants care_team on clinical_inpatient for ETREAT")
	has_reason(d, "break-glass:")
}

test_etreat_without_deny_consent_does_not_break_glass if {
	r := with_consents(req(clinician, "ETREAT", encounter_p1), [])
	d := decide(r)
	allowed(d, "care_team")
	d.alerts == []
	d.row_filter.break_glass == false
}

test_etreat_search_without_patient_does_not_break_glass if {
	d := decide(search(clinician, "ETREAT", encounter))
	allowed(d, "care_team")
	d.alerts == []
	d.row_filter.break_glass == false
}

test_expired_deny_consent_allows if {
	r := with_consents(req(clinician, "TREAT", encounter_p1), [consent("deny", [], [], "2020-01-01", "2025-12-31")])
	d := decide(r)
	allowed(d, "care_team")
	d.alerts == []
}

test_deny_consent_for_different_purpose_allows if {
	r := with_consents(req(clinician, "TREAT", encounter_p1), [consent("deny", ["HRESCH"], [], "2025-01-01", null)])
	allowed(decide(r), "care_team")
}

test_deny_consent_listing_request_purpose_denies if {
	r := with_consents(req(clinician, "TREAT", encounter_p1), [consent("deny", ["HRESCH", "TREAT"], [], "2025-01-01", null)])
	denied(decide(r))
}

test_inactive_deny_consent_ignored if {
	c := object.union(consent("deny", [], [], "2025-01-01", null), {"status": "inactive"})
	allowed(decide(with_consents(req(clinician, "TREAT", encounter_p1), [c])), "care_team")
}

test_future_deny_consent_ignored if {
	r := with_consents(req(clinician, "TREAT", encounter_p1), [consent("deny", [], [], "2027-01-01", null)])
	allowed(decide(r), "care_team")
}

test_deny_consent_for_other_actor_ignored if {
	r := with_consents(req(clinician, "TREAT", encounter_p1), [consent("deny", [], ["ORG-OTHER", "u-other"], "2025-01-01", null)])
	allowed(decide(r), "care_team")
}

test_deny_consent_naming_subject_id_denies if {
	r := with_consents(req(clinician, "TREAT", encounter_p1), [consent("deny", [], ["u-clin"], "2025-01-01", null)])
	denied(decide(r))
}

test_deny_consent_naming_subject_org_denies if {
	r := with_consents(req(partner, "TREAT", encounter_p1), [
		consent("permit", [], ["ORG-HIE1"], "2025-01-01", null),
		consent("deny", [], ["ORG-HIE1"], "2025-01-01", null),
	])
	d := decide(r)
	denied(d)
	has_reason(d, "consent denied:")
}

test_deny_consent_without_patient_is_not_evaluated if {
	r := with_consents(req(clinician, "TREAT", encounter), [consent("deny", [], [], "2025-01-01", null)])
	allowed(decide(r), "care_team")
}

test_date_only_end_includes_the_whole_day if {
	c := consent("deny", [], [], "2025-01-01", "2026-06-15")
	denied(decide(with_consents(req(clinician, "TREAT", encounter_p1), [c])))
}

test_date_only_end_has_passed_the_next_day if {
	c := consent("deny", [], [], "2025-01-01", "2026-06-14")
	allowed(decide(with_consents(req(clinician, "TREAT", encounter_p1), [c])), "care_team")
}

test_rfc3339_period_bounds if {
	active := consent("deny", [], [], "2026-06-15T11:59:59Z", "2026-06-15T12:00:00Z")
	denied(decide(with_consents(req(clinician, "TREAT", encounter_p1), [active])))
	ended := consent("deny", [], [], "2026-06-15T00:00:00Z", "2026-06-15T11:59:59Z")
	allowed(decide(with_consents(req(clinician, "TREAT", encounter_p1), [ended])), "care_team")
	not_started := consent("deny", [], [], "2026-06-15T12:00:01+00:00", null)
	allowed(decide(with_consents(req(clinician, "TREAT", encounter_p1), [not_started])), "care_team")
}

test_deny_consent_with_unparseable_period_still_denies if {
	every bad in ["not-a-date", "2025-02-30", "2025-13-01", "2025-01-01T25:00:00Z", 20250101] {
		c := consent("deny", [], [], bad, bad)
		denied(decide(with_consents(req(clinician, "TREAT", encounter_p1), [c])))
	}
}

test_deny_consent_without_period_applies if {
	c := object.remove(consent("deny", [], [], null, null), ["period"])
	denied(decide(with_consents(req(clinician, "TREAT", encounter_p1), [c])))
}

test_break_glass_does_not_override_labels if {
	r := object.union(
		with_consents(req(clinician, "ETREAT", encounter_p1), [consent("deny", [], [], "2025-01-01", null)]),
		{"resource": {"labels": {"confidentiality": "V", "sensitivity": []}}},
	)
	d := decide(r)
	denied(d)
	has_reason(d, "confidentiality: record is V but the subject's clearance is R")
}

test_break_glass_requires_clinician_role if {
	# partner cannot use ETREAT at all
	r := with_consents(req(partner, "ETREAT", encounter_p1), [consent("deny", [], [], "2025-01-01", null)])
	d := decide(r)
	denied(d)
	has_reason(d, "purpose not permitted:")
}

# ---------------------------------------------------------------------------
# Aggregate-only roles
# ---------------------------------------------------------------------------

test_finance_analyst_dataset_on_clinical_inpatient_is_aggregate_only if {
	d := decide(req(finance_analyst, "HOPERAT", dataset(["clinical_inpatient"])))
	denied(d)
	has_reason(d, "aggregate access only:")
}

test_finance_analyst_fhir_on_clinical_inpatient_is_aggregate_only if {
	subject := object.union(finance_analyst, {"scopes": ["user/*.rs"]})
	d := decide(req(subject, "HOPERAT", encounter))
	denied(d)
	has_reason(d, "aggregate access only:")
}

test_finance_analyst_aggregate_on_clinical_inpatient_allowed if {
	d := decide(req(finance_analyst, "HOPERAT", aggregate(["clinical_inpatient"])))
	allowed(d, "aggregate")
	d.mask_tags == []
	d.row_filter.facility_ids == null
	d.row_filter.payer_org == null
	d.row_filter.consent_permit_org == null
	d.row_filter.purpose == "HOPERAT"
	has_reason(d, "role finance_analyst grants aggregate on clinical_inpatient for HOPERAT")
}

test_aggregate_with_higher_level_reports_aggregate if {
	d := decide(req(claims_officer, "HPAYMT", aggregate(["claims", "finance"])))
	allowed(d, "aggregate")
	d.mask_tags == []
}

test_aggregate_needs_every_domain if {
	d := decide(req(finance_analyst, "HOPERAT", aggregate(["finance", "audit"])))
	denied(d)
	sales := decide(req(object.union(finance_analyst, {"roles": ["sales_analyst"]}), "HOPERAT", aggregate(["sales", "claims"])))
	denied(sales)
	has_reason(sales, "no access: no role of the subject grants access to domain claims")
}

test_aggregate_needs_mart_scope if {
	subject := object.union(finance_analyst, {"scopes": ["hdw/finance.read", "hdw/clinical_inpatient.read"]})
	d := decide(req(subject, "HOPERAT", aggregate(["clinical_inpatient"])))
	denied(d)
	has_reason(d, "scope missing: aggregate access needs hdw/mart.read or hdw/*.read")
	ok := object.union(finance_analyst, {"scopes": ["hdw/mart.read"]})
	allowed(decide(req(ok, "HOPERAT", aggregate(["clinical_inpatient"]))), "aggregate")
}

test_executive_dataset_denied_aggregate_allowed if {
	exec := object.union(finance_analyst, {"roles": ["executive"]})
	denied(decide(req(exec, "HOPERAT", dataset(["finance"]))))
	allowed(decide(req(exec, "HOPERAT", aggregate(["finance", "claims", "clinical_outpatient"]))), "aggregate")
}

# ---------------------------------------------------------------------------
# Mask tags per level
# ---------------------------------------------------------------------------

test_data_scientist_research_claims_is_deidentified if {
	d := decide(req(data_scientist, "HRESCH", dataset(["claims"])))
	allowed(d, "deidentified")
	"patient_id" in d.mask_tags
	d.mask_tags == array.concat(masked_tags, ["patient_id"])
	d.row_filter.facility_ids == null
	d.row_filter.payer_org == null
}

test_data_scientist_finance_is_masked if {
	d := decide(req(data_scientist, "HRESCH", dataset(["finance"])))
	allowed(d, "masked")
	d.mask_tags == masked_tags
}

test_data_scientist_needs_research_purpose if {
	d := decide(req(data_scientist, "HOPERAT", dataset(["sales"])))
	denied(d)
	has_reason(d, "purpose not permitted:")
}

test_claims_officer_clinical_outpatient_is_coded if {
	d := decide(req(claims_officer, "HPAYMT", dataset(["clinical_outpatient"])))
	allowed(d, "coded")
	d.mask_tags == coded_tags
}

test_claims_officer_claims_is_full if {
	d := decide(req(claims_officer, "HPAYMT", dataset(["claims"])))
	allowed(d, "full")
	d.mask_tags == []
	d.row_filter.payer_org == null
}

# ---------------------------------------------------------------------------
# Partners
# ---------------------------------------------------------------------------

test_partner_claims_is_own_with_payer_filter if {
	d := decide(search(partner, "HPAYMT", dataset(["claims"])))
	allowed(d, "own")
	d.mask_tags == []
	d.row_filter.payer_org == "ORG-HIE1"
	d.row_filter.consent_permit_org == null
	d.row_filter.facility_ids == null
}

test_partner_cannot_read_cross_org_aggregates if {
	subject := object.union(partner, {"scopes": ["hdw/mart.read"]})
	d := decide(search(subject, "HPAYMT", aggregate(["claims"])))
	denied(d)
	has_reason(d, "no aggregate access: level own on claims")
	d2 := decide(search(subject, "TREAT", aggregate(["clinical_inpatient"])))
	denied(d2)
	has_reason(d2, "no aggregate access: level consent on clinical_inpatient")
}

test_partner_claims_without_org_denied if {
	d := decide(search(object.union(partner, {"org_id": null}), "HPAYMT", dataset(["claims"])))
	denied(d)
	has_reason(d, "org missing: own access requires subject.org_id")
}

test_partner_search_core_sets_consent_filter if {
	d := decide(search(partner, "TREAT", dataset(["core"])))
	allowed(d, "consent")
	d.row_filter.consent_permit_org == "ORG-HIE1"
	d.row_filter.payer_org == null
}

test_partner_consent_level_without_org_denied if {
	d := decide(search(object.remove(partner, ["org_id"]), "TREAT", dataset(["core"])))
	denied(d)
	has_reason(d, "org missing: consent access requires subject.org_id")
}

test_partner_single_patient_without_permit_denied if {
	d := decide(with_consents(req(partner, "TREAT", encounter_p1), []))
	denied(d)
	has_reason(d, "consent permit missing:")
}

test_partner_single_patient_without_consents_field_denied if {
	d := decide(req(partner, "TREAT", encounter_p1))
	denied(d)
	has_reason(d, "consent permit missing:")
}

test_partner_single_patient_with_permit_for_its_org_allowed if {
	r := with_consents(req(partner, "TREAT", encounter_p1), [consent("permit", ["TREAT"], ["ORG-HIE1"], "2025-01-01", null)])
	d := decide(r)
	allowed(d, "consent")
	d.row_filter.consent_permit_org == "ORG-HIE1"
	d.alerts == []
}

test_partner_permit_for_other_org_denied if {
	r := with_consents(req(partner, "TREAT", encounter_p1), [consent("permit", [], ["ORG-OTHER"], "2025-01-01", null)])
	denied(decide(r))
}

test_partner_permit_without_actor_list_denied if {
	r := with_consents(req(partner, "TREAT", encounter_p1), [consent("permit", [], [], "2025-01-01", null)])
	denied(decide(r))
}

test_partner_expired_permit_denied if {
	r := with_consents(req(partner, "TREAT", encounter_p1), [consent("permit", [], ["ORG-HIE1"], "2024-01-01", "2024-12-31")])
	denied(decide(r))
}

test_partner_permit_for_other_purpose_denied if {
	r := with_consents(req(partner, "TREAT", encounter_p1), [consent("permit", ["HPAYMT"], ["ORG-HIE1"], "2025-01-01", null)])
	denied(decide(r))
}

test_partner_permit_open_start_and_timestamp_end_allowed if {
	r := with_consents(req(partner, "TREAT", encounter_p1), [consent("permit", [], ["ORG-HIE1"], null, "2026-06-15T12:00:00Z")])
	allowed(decide(r), "consent")
	ended := with_consents(req(partner, "TREAT", encounter_p1), [consent("permit", [], ["ORG-HIE1"], null, "2026-06-15T11:00:00Z")])
	denied(decide(ended))
}

test_partner_permit_with_unparseable_period_denied if {
	r := with_consents(req(partner, "TREAT", encounter_p1), [consent("permit", [], ["ORG-HIE1"], "garbage", null)])
	denied(decide(r))
}

test_partner_multi_domain_applies_both_row_filters if {
	r := with_consents(req(partner, "HPAYMT", object.union(dataset(["core", "claims"]), {"patient": "P000001"})), [
		consent("permit", [], ["ORG-HIE1"], "2025-01-01", null),
	])
	d := decide(r)
	allowed(d, "consent")
	d.row_filter.consent_permit_org == "ORG-HIE1"
	d.row_filter.payer_org == "ORG-HIE1"
}

# ---------------------------------------------------------------------------
# Security labels
# ---------------------------------------------------------------------------

labelled(conf, tags) := object.union(req(clinician, "TREAT", encounter_p1), {"resource": {"labels": {"confidentiality": conf, "sensitivity": tags}}})

test_label_v_above_clearance_r_denied if {
	d := decide(labelled("V", []))
	denied(d)
	d.reasons == ["confidentiality: record is V but the subject's clearance is R"]
}

test_label_r_within_clearance_r_allowed if {
	allowed(decide(labelled("R", [])), "care_team")
}

test_label_r_with_default_clearance_denied if {
	r := object.union(labelled("R", []), {"subject": {"clearance": null}})
	d := decide(r)
	denied(d)
	has_reason(d, "confidentiality: record is R but the subject's clearance is N")
}

test_label_unknown_confidentiality_code_denied if {
	d := decide(labelled("X", []))
	denied(d)
	has_reason(d, "confidentiality: unknown record confidentiality code X")
}

test_label_missing_confidentiality_defaults_to_n if {
	r := object.union(req(clinician, "TREAT", encounter_p1), {"resource": {"labels": {"sensitivity": []}}})
	allowed(decide(r), "care_team")
}

test_sensitivity_hiv_not_held_denied if {
	d := decide(labelled("N", ["HIV"]))
	denied(d)
	d.reasons == ["sensitivity: record is tagged HIV, which is not in the subject's sensitivity list"]
}

test_sensitivity_hiv_held_allowed if {
	r := object.union(labelled("N", ["HIV"]), {"subject": {"sensitivity": ["HIV", "PSY"]}})
	d := decide(r)
	allowed(d, "care_team")
	d.row_filter.sensitivity == ["HIV", "PSY"]
}

test_sensitivity_partially_held_denied if {
	r := object.union(labelled("N", ["HIV", "PSY"]), {"subject": {"sensitivity": ["PSY"]}})
	d := decide(r)
	denied(d)
	has_reason(d, "sensitivity: record is tagged HIV")
	not has_reason(d, "sensitivity: record is tagged PSY")
}

# ---------------------------------------------------------------------------
# Audit
# ---------------------------------------------------------------------------

test_auditor_audit_allowed_full if {
	d := decide(search(auditor, "HOPERAT", audit_res))
	allowed(d, "full")
	d.mask_tags == []
	d.row_filter.purpose == "HOPERAT"
	d.reasons == ["role auditor grants full on audit for HOPERAT"]
}

test_auditor_audit_without_domains_defaults_to_audit if {
	d := decide(search(auditor, "HOPERAT", object.remove(audit_res, ["domains"])))
	allowed(d, "full")
}

test_auditor_needs_audit_scope if {
	d := decide(search(object.union(auditor, {"scopes": ["hdw/*.read"]}), "HOPERAT", audit_res))
	denied(d)
	has_reason(d, "scope missing: audit access needs hdw/audit.read")
}

test_sales_analyst_audit_denied if {
	sales := object.union(auditor, {"id": "u-sales", "roles": ["sales_analyst"]})
	d := decide(search(sales, "HOPERAT", audit_res))
	denied(d)
	has_reason(d, "no access: no role of the subject grants access to domain audit for purpose HOPERAT")
}

test_audit_domain_rejected_for_dataset_kind if {
	d := decide(req(auditor, "HOPERAT", dataset(["audit"])))
	denied(d)
	has_reason(d, "invalid resource: domain audit is only valid with kind audit")
}

test_audit_kind_rejects_other_domains if {
	d := decide(req(auditor, "HOPERAT", object.union(audit_res, {"domains": ["claims"]})))
	denied(d)
	has_reason(d, "invalid resource: kind audit only covers domain audit")
}

test_data_engineer_denied_everywhere if {
	eng := object.union(finance_analyst, {"roles": ["data_engineer"]})
	denied(decide(req(eng, "HOPERAT", dataset(["finance"]))))
	denied(decide(req(eng, "HOPERAT", aggregate(["finance"]))))
	denied(decide(req(eng, "HOPERAT", audit_res)))
}

# ---------------------------------------------------------------------------
# Multiple roles and domains
# ---------------------------------------------------------------------------

test_multi_role_picks_most_permissive if {
	subject := object.union(finance_analyst, {"roles": ["finance_analyst", "claims_officer"]})
	d := decide(req(subject, "HPAYMT", dataset(["core"])))
	allowed(d, "full")
	d.mask_tags == []
	d.reasons == ["role claims_officer grants full on core for HPAYMT"]
}

test_multi_role_ignores_roles_without_the_purpose if {
	# data_scientist has full on sales but only for HRESCH; finance_analyst has aggregate.
	subject := object.union(finance_analyst, {"roles": ["finance_analyst", "data_scientist"]})
	d := decide(req(subject, "HOPERAT", dataset(["sales"])))
	denied(d)
	has_reason(d, "aggregate access only:")
	allowed(decide(req(subject, "HRESCH", dataset(["sales"]))), "full")
}

test_multi_domain_picks_least_permissive if {
	d := decide(req(finance_analyst, "HOPERAT", dataset(["finance", "core"])))
	allowed(d, "masked")
	d.mask_tags == masked_tags
	has_reason(d, "role finance_analyst grants full on finance for HOPERAT")
	has_reason(d, "role finance_analyst grants masked on core for HOPERAT")
	has_reason(d, "effective level masked is the least permissive across core, finance")
}

test_multi_domain_with_aggregate_domain_denied if {
	d := decide(req(finance_analyst, "HOPERAT", dataset(["finance", "clinical_inpatient"])))
	denied(d)
	has_reason(d, "aggregate access only: the subject's level on clinical_inpatient is aggregate")
}

test_multi_domain_with_none_domain_denied if {
	d := decide(req(data_scientist, "HRESCH", dataset(["sales", "audit"])))
	denied(d)
	sci := decide(req(object.union(data_scientist, {"roles": ["sales_analyst"]}), "HOPERAT", dataset(["sales", "claims"])))
	denied(sci)
	has_reason(sci, "no access: no role of the subject grants access to domain claims")
}

# ---------------------------------------------------------------------------
# Scopes
# ---------------------------------------------------------------------------

test_smart_v1_wildcard_read_accepted_for_search if {
	subject := object.union(clinician, {"scopes": ["user/*.read"]})
	allowed(decide(search(subject, "TREAT", encounter)), "care_team")
	allowed(decide(req(subject, "TREAT", encounter)), "care_team")
}

test_smart_v1_type_read_accepted if {
	subject := object.union(clinician, {"scopes": ["user/Encounter.read"]})
	allowed(decide(search(subject, "TREAT", encounter)), "care_team")
}

test_smart_v2_type_scope_needs_matching_type if {
	ok := object.union(clinician, {"scopes": ["user/Encounter.rs"]})
	allowed(decide(req(ok, "TREAT", encounter)), "care_team")
	other := object.union(clinician, {"scopes": ["user/Observation.rs"]})
	denied(decide(req(other, "TREAT", encounter)))
}

test_smart_v2_perms_must_cover_action if {
	read_only := object.union(clinician, {"scopes": ["user/*.r"]})
	allowed(decide(req(read_only, "TREAT", encounter)), "care_team")
	d := decide(search(read_only, "TREAT", encounter))
	denied(d)
	has_reason(d, "scope missing: search of FHIR Encounter needs user/Encounter.<perms with s>")
	search_only := object.union(clinician, {"scopes": ["user/Encounter.s"]})
	allowed(decide(search(search_only, "TREAT", encounter)), "care_team")
	denied(decide(req(search_only, "TREAT", encounter)))
	allowed(decide(search(object.union(clinician, {"scopes": ["user/*.cruds"]}), "TREAT", encounter)), "care_team")
}

test_smart_scope_forms_not_accepted if {
	every scope in ["user/*.sr", "user/*.rs?category=vital-signs", "patient/*.rs", "user/*.write", "user/Encounter", "user/*.*"] {
		denied(decide(search(object.union(clinician, {"scopes": [scope]}), "TREAT", encounter)))
	}
}

test_scopes_as_space_separated_string if {
	subject := object.union(clinician, {"scopes": "openid user/*.rs hdw/clinical.read"})
	allowed(decide(req(subject, "TREAT", encounter)), "care_team")
}

test_dataset_needs_scope_for_every_domain if {
	subject := object.union(finance_analyst, {"scopes": ["hdw/finance.read"]})
	allowed(decide(req(subject, "HOPERAT", dataset(["finance"]))), "full")
	d := decide(req(subject, "HOPERAT", dataset(["finance", "core"])))
	denied(d)
	d.reasons == ["scope missing: dataset access needs hdw/<domain>.read or hdw/*.read; missing for core"]
}

test_dataset_clinical_group_scope if {
	subject := object.union(claims_officer, {"scopes": ["hdw/clinical.read"]})
	allowed(decide(req(subject, "HPAYMT", dataset(["clinical_inpatient", "clinical_outpatient"]))), "coded")
	denied(decide(req(subject, "HPAYMT", dataset(["claims"]))))
}

# ---------------------------------------------------------------------------
# Input validation and robustness
# ---------------------------------------------------------------------------

test_missing_purpose_denied if {
	d := decide(object.remove(req(clinician, "TREAT", encounter), ["purpose"]))
	denied(d)
	d.reasons == ["purpose missing: the request must declare a purpose of use (e.g. TREAT, HPAYMT)"]
}

test_empty_purpose_denied if {
	d := decide(req(clinician, "", encounter))
	denied(d)
	has_reason(d, "purpose missing:")
}

test_unknown_purpose_denied if {
	d := decide(req(clinician, "MARKETING", encounter))
	denied(d)
	has_reason(d, "purpose not permitted:")
}

test_empty_input_gives_defined_denial if {
	d := decide({})
	denied(d)
	has_reason(d, "purpose missing:")
}

test_no_input_gives_defined_denial if {
	denied(authz.decision)
}

test_non_object_input_gives_defined_denial if {
	every inp in ["junk", 42, null, [1, 2], true] {
		denied(decide(inp))
	}
}

test_malformed_fields_give_defined_denial if {
	inp := {
		"subject": "u-1",
		"action": ["read"],
		"purpose": 7,
		"resource": {"kind": "fhir", "domains": "claims", "labels": "secret"},
		"consents": "none",
	}
	d := decide(inp)
	denied(d)
	has_reason(d, "invalid action:")
	has_reason(d, "invalid resource: labels must be an object")
}

test_malformed_subject_fields_denied_not_crashing if {
	subject := {"id": 1, "roles": "clinician", "scopes": 5, "facility_ids": "F001", "clearance": 3, "sensitivity": {}, "org_id": []}
	d := decide(req(subject, "TREAT", encounter))
	denied(d)
	has_reason(d, "scope missing:")
}

test_malformed_consents_do_not_crash if {
	r := with_consents(req(clinician, "TREAT", encounter_p1), ["x", 1, {"status": "active"}, {"provision": "deny"}])
	allowed(decide(r), "care_team")
}

test_invalid_action_denied if {
	d := decide(object.union(req(clinician, "TREAT", encounter), {"action": "delete"}))
	denied(d)
	d.reasons == ["invalid action: expected read, search, export or lookup, got delete"]
}

test_invalid_kind_denied if {
	d := decide(req(clinician, "TREAT", {"kind": "sql", "domains": ["core"]}))
	denied(d)
	has_reason(d, "invalid resource: kind must be one of")
}

test_fhir_requires_type if {
	d := decide(req(clinician, "TREAT", object.remove(encounter, ["type"])))
	denied(d)
	has_reason(d, "invalid resource: type (the FHIR resource type) is required for kind fhir")
}

test_unknown_domain_denied if {
	d := decide(req(finance_analyst, "HOPERAT", dataset(["finance", "payroll"])))
	denied(d)
	has_reason(d, "invalid resource: unknown domain payroll")
}

test_empty_domains_denied if {
	d := decide(req(finance_analyst, "HOPERAT", dataset([])))
	denied(d)
	has_reason(d, "invalid resource: domains must list at least one domain")
}

test_no_recognised_role_denied if {
	subject := object.union(clinician, {"roles": ["offline_access", "uma_authorization"]})
	d := decide(req(subject, "TREAT", encounter))
	denied(d)
	has_reason(d, "no role: the subject has no recognised hdw role")
}

test_unrelated_keycloak_roles_ignored if {
	subject := object.union(clinician, {"roles": ["offline_access", "clinician", "default-roles-hdw"]})
	allowed(decide(req(subject, "TREAT", encounter)), "care_team")
}

test_row_filter_defaults if {
	subject := object.remove(claims_officer, ["clearance", "sensitivity"])
	d := decide(req(subject, "HPAYMT", dataset(["finance"])))
	allowed(d, "full")
	d.row_filter == {
		"purpose": "HPAYMT",
		"facility_ids": null,
		"payer_org": null,
		"max_confidentiality": "N",
		"sensitivity": [],
		"consent_permit_org": null,
		"break_glass": false,
	}
}

test_unknown_clearance_treated_as_n if {
	d := decide(req(object.union(claims_officer, {"clearance": "TOP"}), "HPAYMT", dataset(["finance"])))
	d.row_filter.max_confidentiality == "N"
}

test_broken_policy_data_still_denies if {
	inp := req(clinician, "TREAT", encounter)
	no_ranks := authz.decision with input as inp with data.hdw.level_rank as {}
	denied(no_ranks)
	no_roles := authz.decision with input as inp with data.hdw.roles as {}
	denied(no_roles)
}

test_allow_rule_matches_decision if {
	authz.allow with input as req(clinician, "TREAT", encounter)
	not authz.allow with input as req(clinician, "HPAYMT", encounter)
}

# ---------------------------------------------------------------------------
# diagnostics domain (lab and imaging orders, results, reports, documents)
# ---------------------------------------------------------------------------

test_clinician_diagnostics_is_care_team if {
	subject := object.union(clinician, {"scopes": ["hdw/diagnostics.read"]})
	d := decide(req(subject, "TREAT", dataset(["diagnostics"])))
	allowed(d, "care_team")
}

test_clinician_diagnostics_needs_dataset_scope if {
	d := decide(req(clinician, "TREAT", dataset(["diagnostics"])))
	denied(d)
	has_reason(d, "scope missing")
}

test_claims_officer_diagnostics_is_coded if {
	d := decide(req(claims_officer, "HPAYMT", dataset(["diagnostics"])))
	allowed(d, "coded")
	d.mask_tags == coded_tags
}

test_finance_analyst_diagnostics_rows_denied if {
	d := decide(req(finance_analyst, "HOPERAT", dataset(["diagnostics"])))
	denied(d)
	has_reason(d, "aggregate access only")
}

test_finance_analyst_diagnostics_aggregate_allowed if {
	d := decide(req(finance_analyst, "HOPERAT", aggregate(["diagnostics"])))
	allowed(d, "aggregate")
}

test_data_scientist_diagnostics_is_deidentified if {
	d := decide(req(data_scientist, "HRESCH", dataset(["diagnostics"])))
	allowed(d, "deidentified")
	"patient_id" in d.mask_tags
}

test_auditor_has_no_diagnostics if {
	d := decide(req(auditor, "HOPERAT", dataset(["diagnostics"])))
	denied(d)
}

# ---------------------------------------------------------------------------
# pharmacy domain (medicines, prescriptions, dispensing)
# ---------------------------------------------------------------------------

test_clinician_pharmacy_is_care_team if {
	subject := object.union(clinician, {"scopes": ["hdw/pharmacy.read"]})
	d := decide(req(subject, "TREAT", dataset(["pharmacy"])))
	allowed(d, "care_team")
}

test_finance_analyst_pharmacy_aggregate_only if {
	d := decide(req(finance_analyst, "HOPERAT", dataset(["pharmacy"])))
	denied(d)
	has_reason(d, "aggregate access only")
}

test_data_scientist_pharmacy_is_deidentified if {
	d := decide(req(data_scientist, "HRESCH", dataset(["pharmacy"])))
	allowed(d, "deidentified")
}

test_auditor_has_no_pharmacy if {
	d := decide(req(auditor, "HOPERAT", dataset(["pharmacy"])))
	denied(d)
}

# ---------------------------------------------------------------------------
# operations domain (assets, devices, wards, staffing, utilities; no patient data)
# ---------------------------------------------------------------------------

test_finance_analyst_operations_is_full if {
	d := decide(req(finance_analyst, "HOPERAT", dataset(["operations"])))
	allowed(d, "full")
	d.mask_tags == []
}

test_claims_officer_has_no_operations if {
	d := decide(req(claims_officer, "HPAYMT", dataset(["operations"])))
	denied(d)
}

test_partner_has_no_operations if {
	d := decide(req(partner, "TREAT", dataset(["operations"])))
	denied(d)
}

# ---------------------------------------------------------------------------
# Bulk export ($export): partners and data scientists only, FHIR only, never break-glass
# ---------------------------------------------------------------------------

export(subject, purpose, resource) := object.union(req(subject, purpose, resource), {"action": "export"})

data_scientist_fhir := object.union(data_scientist, {"scopes": ["hdw/*.read", "user/*.rs"]})

test_partner_may_export_with_consent if {
	d := decide(export(partner, "TREAT", encounter))
	allowed(d, "consent")
}

test_data_scientist_export_is_deidentified if {
	d := decide(export(data_scientist_fhir, "HRESCH", encounter))
	allowed(d, "deidentified")
	"name" in d.mask_tags
}

test_clinician_may_not_export if {
	d := decide(export(clinician, "TREAT", encounter))
	denied(d)
	"bulk export not permitted: none of the subject's roles allows bulk export" in d.reasons
}

test_export_never_under_break_glass if {
	both := object.union(clinician, {"roles": ["clinician", "partner"], "org_id": "ORG-HIE1"})
	d := decide(export(both, "ETREAT", encounter))
	denied(d)
	"bulk export is not available under break-glass (ETREAT)" in d.reasons
}

test_export_is_for_fhir_only if {
	d := decide(export(partner, "TREAT", dataset(["claims"])))
	denied(d)
	"bulk export is for FHIR resources only" in d.reasons
}

test_export_needs_a_search_scope if {
	d := decide(export(data_scientist, "HRESCH", encounter))
	denied(d)
}

# ---------------------------------------------------------------------------
# Identifier lookup (Afya ID): who may find a person by which identifier
# ---------------------------------------------------------------------------

patient_res := {"kind": "fhir", "type": "Patient", "domains": ["core"]}

lookup(subject, purpose, system) := object.union(req(subject, purpose, object.union(patient_res, {"identifier_system": system})), {"action": "lookup"})

claims_officer_fhir := object.union(claims_officer, {"scopes": ["user/*.rs", "hdw/*.read"]})

data_steward := {
	"id": "u-steward",
	"roles": ["data_steward"],
	"scopes": ["user/*.rs"],
	"facility_ids": [],
	"clearance": "V",
	"sensitivity": [],
	"org_id": null,
}

test_clinician_may_look_up_by_national_id if {
	d := decide(lookup(clinician, "TREAT", "national-id"))
	d.allow == true
}

test_claims_officer_may_look_up_by_sha_and_insurer_numbers if {
	decide(lookup(claims_officer_fhir, "HPAYMT", "sha")).allow == true
	decide(lookup(claims_officer_fhir, "HPAYMT", "insurer/ORG-PAYA")).allow == true
}

test_claims_officer_may_not_look_up_by_national_id if {
	d := decide(lookup(claims_officer_fhir, "HPAYMT", "national-id"))
	denied(d)
	"identifier lookup by national-id not permitted for the subject's roles" in d.reasons
}

test_data_scientist_may_not_look_up if {
	d := decide(lookup(data_scientist_fhir, "HRESCH", "national-id"))
	denied(d)
	"identifier lookup not permitted: none of the subject's roles may look people up" in d.reasons
}

test_lookup_is_for_patients_only if {
	d := decide(object.union(lookup(clinician, "TREAT", "national-id"), {"resource": object.union(encounter, {"identifier_system": "national-id"})}))
	denied(d)
	"identifier lookup is for FHIR Patient only" in d.reasons
}

test_data_steward_reads_a_record_with_an_alert if {
	d := decide(req(data_steward, "HOPERAT", object.union(encounter, {"patient": "AFY-0000-0000-000"})))
	allowed(d, "full")
	d.alerts == ["steward_access"]
}

# ---------------------------------------------------------------------------
# Access grants (migration 040): input.grants, names "grant:<id>", also listed in subject.roles
# ---------------------------------------------------------------------------

# A person with no built-in role at all, holding one grant.
grantee(roles, scopes) := {
	"id": "u-grantee",
	"roles": roles,
	"scopes": scopes,
	"facility_ids": [],
	"clearance": "N",
	"sensitivity": [],
	"org_id": null,
}

with_grants(r, grants) := object.union(r, {"grants": grants})

grant_deid := {"grant:7": {"purposes": ["HRESCH"], "levels": {"core": "deidentified"}}}

test_grant_alone_gives_its_level if {
	d := decide(with_grants(search(grantee(["grant:7"], ["user/*.rs"]), "HRESCH", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), grant_deid))
	allowed(d, "deidentified")
	"patient_id" in d.mask_tags
}

test_grant_not_listed_in_roles_does_nothing if {
	d := decide(with_grants(search(grantee([], ["user/*.rs"]), "HRESCH", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), grant_deid))
	denied(d)
}

test_grant_without_matching_input_grants_is_unknown_role if {
	# A token role named like a grant, with no grant in the input, is not a role.
	d := decide(search(grantee(["grant:7"], ["user/*.rs"]), "HRESCH", {"kind": "fhir", "type": "Patient", "domains": ["core"]}))
	denied(d)
}

test_grant_wrong_purpose_denied if {
	d := decide(with_grants(search(grantee(["grant:7"], ["user/*.rs"]), "TREAT", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), grant_deid))
	denied(d)
}

test_grant_other_domain_denied if {
	d := decide(with_grants(search(grantee(["grant:7"], ["user/*.rs"]), "HRESCH", {"kind": "fhir", "type": "Encounter", "domains": ["clinical_inpatient"]}), grant_deid))
	denied(d)
}

test_grant_still_needs_scope if {
	d := decide(with_grants(search(grantee(["grant:7"], []), "HRESCH", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), grant_deid))
	denied(d)
}

test_grant_full_level_is_identified if {
	g := {"grant:8": {"purposes": ["HOPERAT"], "levels": {"core": "full"}}}
	d := decide(with_grants(search(grantee(["grant:8"], ["user/*.rs"]), "HOPERAT", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), g))
	allowed(d, "full")
	d.mask_tags == []
}

test_grant_aggregate_only_reads_mart if {
	g := {"grant:9": {"purposes": ["HOPERAT"], "levels": {"finance": "aggregate"}}}
	s := grantee(["grant:9"], ["hdw/mart.read", "hdw/finance.read"])
	allowed(decide(with_grants(search(s, "HOPERAT", aggregate(["finance"])), g)), "aggregate")
	denied(decide(with_grants(search(s, "HOPERAT", dataset(["finance"])), g)))
}

test_grant_cannot_export if {
	g := {"grant:7": {"purposes": ["HRESCH"], "levels": {"core": "deidentified"}, "export": true}}
	r := object.union(search(grantee(["grant:7"], ["user/*.rs"]), "HRESCH", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), {"action": "export"})
	denied(decide(with_grants(r, g)))
}

test_grant_cannot_look_people_up if {
	g := {"grant:7": {"purposes": ["HRESCH"], "levels": {"core": "full"}, "lookup": ["*"]}}
	r := object.union(search(grantee(["grant:7"], ["user/*.rs"]), "HRESCH", {"kind": "fhir", "type": "Patient", "domains": ["core"], "identifier_system": "national-id"}), {"action": "lookup"})
	denied(decide(with_grants(r, g)))
}

test_grant_cannot_use_a_built_in_role_name if {
	# A grant keyed "clinician" is ignored: only "grant:" names are taken from input.grants.
	g := {"clinician": {"purposes": ["TREAT"], "levels": {"core": "full"}}}
	d := decide(with_grants(search(grantee(["clinician"], ["user/*.rs"]), "TREAT", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), g))
	# The built-in clinician role still applies (care_team, needs facility), so this is denied for the missing facility,
	# not allowed at the grant's "full".
	denied(d)
}

test_grant_adds_to_a_built_in_role if {
	# A clinician with an extra grant for research gets the research level for HRESCH.
	s := object.union(clinician, {"roles": ["clinician", "grant:7"]})
	d := decide(with_grants(search(s, "HRESCH", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), grant_deid))
	allowed(d, "deidentified")
}

test_grant_consent_level_needs_org_and_permit if {
	g := {"grant:11": {"purposes": ["TREAT"], "levels": {"core": "consent"}}}
	no_org := grantee(["grant:11"], ["user/*.rs"])
	denied(decide(with_grants(search(no_org, "TREAT", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), g)))
	org := object.union(no_org, {"org_id": "ORG-HIE1"})
	allowed(decide(with_grants(search(org, "TREAT", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), g)), "consent")
}

test_grant_does_not_see_labelled_records if {
	# Grantees have clearance N and no sensitivity tags: a restricted record stays hidden even at "full".
	g := {"grant:8": {"purposes": ["HOPERAT"], "levels": {"core": "full"}}}
	res := {"kind": "fhir", "type": "Patient", "domains": ["core"], "patient": "P000001", "labels": {"confidentiality": "R", "sensitivity": []}}
	denied(decide(with_grants(with_consents(req(grantee(["grant:8"], ["user/*.rs"]), "HOPERAT", res), []), g)))
}

test_grant_malformed_input_grants_is_ignored if {
	d := decide(object.union(search(grantee(["grant:7"], ["user/*.rs"]), "HRESCH", {"kind": "fhir", "type": "Patient", "domains": ["core"]}), {"grants": "nonsense"}))
	denied(d)
}
