# Access decision for the health data warehouse Data API.
#
# The API calls POST /v1/data/hdw/authz/decision with {"input": ...}.
# Input and output shapes: docs/CONTRACT.md, section "Policy decision (OPA)".
# Static configuration (role matrix, purposes, mask tags, ranks) lives in
# policy/hdw/data.json and is loaded as data.hdw.
#
# `decision` is defined for every input, including malformed or empty ones:
# anything that cannot be validated is denied with a reason.
package hdw.authz

# ---------------------------------------------------------------------------
# Public rules
# ---------------------------------------------------------------------------

default allow := false

allow if {
	count(_invalid) == 0
	count(_denials) == 0
	_level_rank[_effective_level] > 0
}

default decision := {
	"allow": false,
	"level": "none",
	"reasons": ["policy error: the request could not be evaluated"],
	"mask_tags": [],
	"row_filter": null,
	"alerts": [],
}

decision := {
	"allow": true,
	"level": _output_level,
	"reasons": _allow_reasons,
	"mask_tags": _mask_tags,
	"row_filter": _row_filter,
	"alerts": _alerts,
} if allow

decision := {
	"allow": false,
	"level": "none",
	"reasons": _deny_reasons,
	"mask_tags": [],
	"row_filter": null,
	"alerts": [],
} if not allow

# ---------------------------------------------------------------------------
# Configuration (policy/hdw/data.json)
# ---------------------------------------------------------------------------

# Reference data.hdw.<key> directly: data.hdw as a whole contains this package
# (data.hdw.authz), so referencing it would be recursive.
# Access grants (migration 040). The API reads the caller's active grants and passes them as input.grants, a map from
# "grant:<id>" to a role-shaped config ({"purposes": [...], "levels": {<domain>: <level>}}), and adds the same names to
# subject.roles. A grant is then decided exactly like a role: its purposes, its level per domain, the scope and
# consent checks. Only names with the "grant:" prefix count, so a grant can never stand in for a built-in role, and
# built-in roles win if a name ever clashed. A grant gives no export or identifier-lookup right (those read
# data.hdw.roles directly) and no clearance or sensitivity: records labelled R or V stay hidden from a grantee.
_grant_cfg := {name: cfg |
	some name, cfg in _obj(object.get(_input, "grants", {}))
	startswith(name, "grant:")
	is_object(cfg)
}

_role_cfg := object.union(_grant_cfg, data.hdw.roles)

_level_rank := data.hdw.level_rank

_level_by_rank := {rank: level | some level, rank in _level_rank}

_conf_rank := data.hdw.confidentiality_rank

_known_domains := {d | some d in data.hdw.domains}

_kinds := {"fhir", "dataset", "aggregate", "audit"}

_actions := {"read", "search", "export", "lookup"}

# SMART v2 permission letter each action needs. A bulk export ($export) is a search of every record of a type.
_perm_letter := {"read": "r", "search": "s", "export": "s", "lookup": "s"}

# ---------------------------------------------------------------------------
# Type-safe helpers
# ---------------------------------------------------------------------------

_obj(x) := x if {
	is_object(x)
} else := {}

_arr(x) := x if {
	is_array(x)
} else := []

# Non-empty strings in x. x may be an array or a single string; anything else gives [].
_strs(x) := [s | some s in x; is_string(s); s != ""] if {
	is_array(x)
} else := [x] if {
	is_string(x)
	x != ""
} else := []

# x when it is a non-empty string, otherwise undefined.
_nonempty_str(x) := x if {
	is_string(x)
	x != ""
}

# ---------------------------------------------------------------------------
# Normalised input
# ---------------------------------------------------------------------------

_input := input if {
	is_object(input)
} else := {}

_subject := _obj(object.get(_input, "subject", {}))

_resource := _obj(object.get(_input, "resource", {}))

_subject_id := _nonempty_str(object.get(_subject, "id", null))

_org_id := _nonempty_str(object.get(_subject, "org_id", null))

_roles := {r | some r in _strs(object.get(_subject, "roles", []))}

# Scopes arrive as an array; a raw space-separated `scope` claim is accepted too.
_scopes := {t |
	some s in _strs(object.get(_subject, "scopes", []))
	some t in split(s, " ")
	t != ""
}

_facility_ids := _strs(object.get(_subject, "facility_ids", []))

_subject_sensitivity := _strs(object.get(_subject, "sensitivity", []))

# Missing or unrecognised clearance is treated as the lowest code, N.
_clearance := c if {
	c := object.get(_subject, "clearance", null)
	is_string(c)
	c in object.keys(_conf_rank)
} else := "N"

_purpose := _nonempty_str(object.get(_input, "purpose", null))

_raw_action := object.get(_input, "action", null)

_action := _raw_action if _raw_action in _actions

_raw_kind := object.get(_resource, "kind", null)

_kind := _raw_kind if _raw_kind in _kinds

_fhir_type := t if {
	t := object.get(_resource, "type", null)
	is_string(t)
	regex.match(`^[A-Za-z][A-Za-z0-9]*$`, t)
}

_listed_domains := {d | some d in _strs(object.get(_resource, "domains", []))}

# kind audit implies domain audit when the request lists no domains.
_domains := {"audit"} if {
	_kind == "audit"
	count(_listed_domains) == 0
} else := _listed_domains

_patient := _nonempty_str(object.get(_resource, "patient", null))

_raw_labels := object.get(_resource, "labels", null)

_labels := _raw_labels if is_object(_raw_labels)

# Missing or null labels.confidentiality means N.
_record_confidentiality := c if {
	c := object.get(_labels, "confidentiality", null)
	c != null
} else := "N"

_record_sensitivity := _strs(object.get(_labels, "sensitivity", []))

_raw_consents := object.get(_input, "consents", null)

_consents_given if is_array(_raw_consents)

_consents := [c | some c in _arr(_raw_consents); is_object(c)]

# ---------------------------------------------------------------------------
# Request validation. When anything here fails, only these reasons are
# reported (later checks would just repeat the same problem).
# ---------------------------------------------------------------------------

_valid if count(_invalid) == 0

_invalid contains "purpose missing: the request must declare a purpose of use (e.g. TREAT, HPAYMT)" if {
	not _purpose
}

_invalid contains msg if {
	not _action
	msg := sprintf("invalid action: expected read, search, export or lookup, got %v", [_raw_action])
}

_invalid contains msg if {
	not _kind
	msg := sprintf("invalid resource: kind must be one of fhir, dataset, aggregate, audit; got %v", [_raw_kind])
}

_invalid contains "invalid resource: type (the FHIR resource type) is required for kind fhir" if {
	_kind == "fhir"
	not _fhir_type
}

_invalid contains "invalid resource: domains must list at least one domain" if {
	_kind
	count(_domains) == 0
}

_invalid contains msg if {
	some d in _domains
	not d in _known_domains
	msg := sprintf("invalid resource: unknown domain %v", [d])
}

_invalid contains "invalid resource: domain audit is only valid with kind audit" if {
	_kind != "audit"
	"audit" in _domains
}

_invalid contains msg if {
	_kind == "audit"
	some d in _domains
	d != "audit"
	d in _known_domains
	msg := sprintf("invalid resource: kind audit only covers domain audit, got %v", [d])
}

_invalid contains "invalid resource: labels must be an object" if {
	_raw_labels != null
	not is_object(_raw_labels)
}

# ---------------------------------------------------------------------------
# Roles and levels
# ---------------------------------------------------------------------------

_known_roles := {r | some r in _roles; _role_cfg[r]}

# Only roles whose purposes include the request purpose count.
_qualifying_roles := {r |
	some r in _known_roles
	_purpose in _role_cfg[r].purposes
}

_role_level(role, domain) := object.get(object.get(_role_cfg[role], "levels", {}), domain, "none")

# Most permissive level per requested domain across qualifying roles (0 = none).
_domain_rank[d] := max({0} | {_level_rank[_role_level(r, d)] | some r in _qualifying_roles}) if {
	some d in _domains
}

_domain_level[d] := _level_by_rank[rank] if {
	some d, rank in _domain_rank
}

# The role that supplies each domain's level (alphabetically first on ties). Used for reasons.
_granting_role[d] := sort({r | some r in _qualifying_roles; _level_rank[_role_level(r, d)] == rank})[0] if {
	some d, rank in _domain_rank
	rank > 0
}

# Least permissive level across the requested domains.
_effective_level := _level_by_rank[min({rank | some rank in _domain_rank})]

_output_level := "aggregate" if {
	_kind == "aggregate"
} else := _effective_level

# Levels whose row restrictions (rule 6) apply: the level of every requested
# domain. Aggregate resources return mart data only and carry no row restriction.
_row_levels := {level | some level in _domain_level} if {
	_kind != "aggregate"
} else := set()

# ---------------------------------------------------------------------------
# Checks. Every failed check adds a human-readable reason.
# ---------------------------------------------------------------------------

# Purpose and role.
_denials contains "no role: the subject has no recognised hdw role" if {
	_valid
	count(_known_roles) == 0
}

_denials contains msg if {
	_valid
	count(_known_roles) > 0
	count(_qualifying_roles) == 0
	msg := sprintf(
		"purpose not permitted: none of the subject's roles (%s) allows purpose %s",
		[concat(", ", sort(_known_roles)), _purpose],
	)
}

# Domain access.
_denials contains msg if {
	_valid
	count(_qualifying_roles) > 0
	some d, rank in _domain_rank
	rank == 0
	msg := sprintf("no access: no role of the subject grants access to domain %s for purpose %s", [d, _purpose])
}

_denials contains msg if {
	_valid
	_kind != "aggregate"
	_effective_level == "aggregate"
	msg := sprintf(
		"aggregate access only: the subject's level on %s is aggregate, so only kind aggregate (mart) resources are allowed",
		[concat(", ", sort({d | some d, level in _domain_level; level == "aggregate"}))],
	)
}

# External organisations (levels scoped to their own patients or members) never see
# cross-organisation aggregates: mart figures cover every payer and facility.
_denials contains msg if {
	_valid
	_kind == "aggregate"
	some d, level in _domain_level
	level in {x | some x in data.hdw.aggregate_excluded_levels}
	msg := sprintf(
		"no aggregate access: level %s on %s is limited to the subject's own organisation, and mart figures cover all organisations",
		[level, d],
	)
}

# Bulk export ($export): only roles marked "export" in data.json, only for FHIR, never under break-glass.
_denials contains "bulk export not permitted: none of the subject's roles allows bulk export" if {
	_valid
	_action == "export"
	not _may_export
}

_denials contains "bulk export is for FHIR resources only" if {
	_valid
	_action == "export"
	_kind != "fhir"
}

_denials contains "bulk export is not available under break-glass (ETREAT)" if {
	_valid
	_action == "export"
	_purpose == "ETREAT"
}

_may_export if {
	some r in _roles
	object.get(object.get(data.hdw.roles, r, {}), "export", false) == true
}

# Identifier lookup (the Afya ID register, migration 029): finding a person by national ID, hospital number, SHA
# number or insurer's member number. Only roles with a "lookup" list in data.json, only by the identifier systems on
# it ("*" all, "insurer/*" any insurer), and only for FHIR Patient. resource.identifier_system names the system.
_lookup_systems := {s |
	some r in _roles
	some s in object.get(object.get(data.hdw.roles, r, {}), "lookup", [])
}

_ident_system := object.get(_resource, "identifier_system", "")

_lookup_system_ok if "*" in _lookup_systems

_lookup_system_ok if _ident_system in _lookup_systems

_lookup_system_ok if {
	startswith(_ident_system, "insurer/")
	"insurer/*" in _lookup_systems
}

_denials contains "identifier lookup not permitted: none of the subject's roles may look people up" if {
	_valid
	_action == "lookup"
	count(_lookup_systems) == 0
}

_denials contains msg if {
	_valid
	_action == "lookup"
	count(_lookup_systems) > 0
	not _lookup_system_ok
	msg := sprintf("identifier lookup by %v not permitted for the subject's roles", [_ident_system])
}

_denials contains "identifier lookup is for FHIR Patient only" if {
	_valid
	_action == "lookup"
	not _lookup_is_patient
}

_lookup_is_patient if {
	_kind == "fhir"
	_fhir_type == "Patient"
}

# Scopes.
_denials contains msg if {
	_valid
	_kind == "fhir"
	not _fhir_scope_ok
	letter := _perm_letter[_action]
	msg := sprintf(
		"scope missing: %s of FHIR %s needs user/%s.<perms with %s> or user/*.<perms with %s> (SMART v2), or user/%s.read or user/*.read (SMART v1)",
		[_action, _fhir_type, _fhir_type, letter, letter, _fhir_type],
	)
}

_denials contains msg if {
	_valid
	_kind == "dataset"
	count(_missing_dataset_scopes) > 0
	msg := sprintf(
		"scope missing: dataset access needs hdw/<domain>.read or hdw/*.read; missing for %s",
		[concat(", ", sort(_missing_dataset_scopes))],
	)
}

_denials contains "scope missing: aggregate access needs hdw/mart.read or hdw/*.read" if {
	_valid
	_kind == "aggregate"
	not "hdw/mart.read" in _scopes
	not "hdw/*.read" in _scopes
}

_denials contains "scope missing: audit access needs hdw/audit.read" if {
	_valid
	_kind == "audit"
	not "hdw/audit.read" in _scopes
}

# Row restrictions required by the level.
_denials contains "facility missing: care_team access requires a non-empty subject.facility_ids" if {
	_valid
	"care_team" in _row_levels
	count(_facility_ids) == 0
}

_denials contains msg if {
	_valid
	some level in ["own", "consent"]
	level in _row_levels
	not _org_id
	msg := sprintf("org missing: %s access requires subject.org_id", [level])
}

# Consent (single-patient requests).
_denials contains msg if {
	_valid
	_deny_consent_applies
	not _break_glass
	msg := sprintf("consent denied: an active deny consent for patient %s covers purpose %s", [_patient, _purpose])
}

_denials contains msg if {
	_valid
	_patient
	"consent" in _row_levels
	_org_id
	not _permit_consent_for_org
	msg := sprintf(
		"consent permit missing: consent-level access to patient %s requires an active permit consent naming org %s for purpose %s",
		[_patient, _org_id, _purpose],
	)
}

# Security labels (single records). Break-glass does not override these.
_denials contains msg if {
	_valid
	_labels
	not _record_confidentiality in object.keys(_conf_rank)
	msg := sprintf("confidentiality: unknown record confidentiality code %v", [_record_confidentiality])
}

_denials contains msg if {
	_valid
	_labels
	_conf_rank[_record_confidentiality] > _conf_rank[_clearance]
	msg := sprintf(
		"confidentiality: record is %s but the subject's clearance is %s",
		[_record_confidentiality, _clearance],
	)
}

_denials contains msg if {
	_valid
	_labels
	some tag in _record_sensitivity
	not tag in _subject_sensitivity
	msg := sprintf("sensitivity: record is tagged %s, which is not in the subject's sensitivity list", [tag])
}

# ---------------------------------------------------------------------------
# Scope matching
# ---------------------------------------------------------------------------

# FHIR: user/<Type>.<perms> or user/*.<perms>.
_fhir_scope_ok if {
	some scope in _scopes
	some prefix in [concat("", ["user/", _fhir_type, "."]), "user/*."]
	startswith(scope, prefix)
	_fhir_perms_ok(substring(scope, count(prefix), -1))
}

# SMART v1: .read covers both read and search.
_fhir_perms_ok(perms) if perms == "read"

# SMART v2: an ordered subset of c r u d s containing the action's letter.
_fhir_perms_ok(perms) if {
	regex.match(`^c?r?u?d?s?$`, perms)
	contains(perms, _perm_letter[_action])
}

_missing_dataset_scopes := {d | some d in _domains; not _dataset_scope_granted(d)}

_dataset_scope_granted(_) if "hdw/*.read" in _scopes

_dataset_scope_granted(d) if concat("", ["hdw/", d, ".read"]) in _scopes

# Group scopes from data.json, e.g. hdw/clinical.read covers both clinical domains.
_dataset_scope_granted(d) if {
	some alias, covered in data.hdw.dataset_scope_aliases
	d in covered
	concat("", ["hdw/", alias, ".read"]) in _scopes
}

# ---------------------------------------------------------------------------
# Consent evaluation
# ---------------------------------------------------------------------------

_now_ns := time.now_ns()

_day_ns := ((24 * 60) * 60) * 1000000000

# Only strings shaped like a date or an RFC3339 timestamp are parsed, so
# time.parse_rfc3339_ns is not handed arbitrary text. Anything else leaves the
# bound undefined (see _period_covers_now / _period_excludes_now).
_date_only := `^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$`

_date_time := `^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]+)?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$`

_provision(c) := _obj(object.get(c, "provision", {}))

_period(c) := _obj(object.get(c, "period", {}))

_consent_type(c) := object.get(_provision(c), "type", null)

_consent_active(c) if object.get(c, "status", null) == "active"

_consent_purposes(c) := _strs(object.get(_provision(c), "purpose", []))

_consent_actors(c) := _strs(object.get(_provision(c), "actor", []))

# A date-only start means 00:00:00Z on that day.
_start_ns(s) := time.parse_rfc3339_ns(concat("", [s, "T00:00:00Z"])) if {
	regex.match(_date_only, s)
} else := time.parse_rfc3339_ns(s) if {
	regex.match(_date_time, s)
}

# Exclusive upper limit: a date-only end includes the whole day (UTC).
_end_limit_ns(e) := time.parse_rfc3339_ns(concat("", [e, "T00:00:00Z"])) + _day_ns if {
	regex.match(_date_only, e)
} else := time.parse_rfc3339_ns(e) + 1 if {
	regex.match(_date_time, e)
}

_period_start_ok(c) if object.get(_period(c), "start", null) == null

_period_start_ok(c) if {
	s := object.get(_period(c), "start", null)
	is_string(s)
	_now_ns >= _start_ns(s)
}

_period_end_ok(c) if object.get(_period(c), "end", null) == null

_period_end_ok(c) if {
	e := object.get(_period(c), "end", null)
	is_string(e)
	_now_ns < _end_limit_ns(e)
}

# The period positively covers now (used for permits: unparseable dates do not count).
_period_covers_now(c) if {
	_period_start_ok(c)
	_period_end_ok(c)
}

# The period positively excludes now (used for denials: unparseable dates still deny).
_period_excludes_now(c) if {
	s := object.get(_period(c), "start", null)
	is_string(s)
	_now_ns < _start_ns(s)
}

_period_excludes_now(c) if {
	e := object.get(_period(c), "end", null)
	is_string(e)
	_now_ns >= _end_limit_ns(e)
}

_consent_purpose_matches(c) if count(_consent_purposes(c)) == 0

_consent_purpose_matches(c) if _purpose in _consent_purposes(c)

_consent_actor_matches(c) if count(_consent_actors(c)) == 0

_consent_actor_matches(c) if _org_id in _consent_actors(c)

_consent_actor_matches(c) if _subject_id in _consent_actors(c)

_deny_consent_applies if {
	_patient
	_consents_given
	some c in _consents
	_consent_type(c) == "deny"
	_consent_active(c)
	not _period_excludes_now(c)
	_consent_purpose_matches(c)
	_consent_actor_matches(c)
}

# For consent-level (partner) access to one patient: a permit naming the subject's org.
_permit_consent_for_org if {
	_patient
	some c in _consents
	_consent_type(c) == "permit"
	_consent_active(c)
	_period_covers_now(c)
	_consent_purpose_matches(c)
	_org_id in _consent_actors(c)
}

# Clinician emergency override of an applicable deny consent.
_break_glass if {
	_deny_consent_applies
	_purpose == "ETREAT"
	"clinician" in _roles
}

# ---------------------------------------------------------------------------
# Decision parts
# ---------------------------------------------------------------------------

_mask_tags := object.get(data.hdw.mask_tags, _output_level, [])

_alerts := ["break_glass"] if {
	_break_glass
} else := ["steward_access"] if {
	# A data steward opening a person's record (the records viewer): every one is reviewed, as break-glass is.
	"data_steward" in _roles
	_resource.patient
} else := []

_break_glass_flag if {
	_break_glass
} else := false

_row_filter := {
	"purpose": _purpose,
	"facility_ids": _rf_facility_ids,
	"payer_org": _rf_payer_org,
	"max_confidentiality": _clearance,
	"sensitivity": _subject_sensitivity,
	"consent_permit_org": _rf_consent_permit_org,
	"break_glass": _break_glass_flag,
}

_rf_facility_ids := _facility_ids if {
	"care_team" in _row_levels
} else := null

_rf_payer_org := _org_id if {
	"own" in _row_levels
	_org_id
} else := null

_rf_consent_permit_org := _org_id if {
	"consent" in _row_levels
	_org_id
} else := null

_grant_reasons := [msg |
	some d in sort(_domains)
	msg := sprintf("role %s grants %s on %s for %s", [_granting_role[d], _domain_level[d], d, _purpose])
]

_notes contains [1, msg] if {
	_kind != "aggregate"
	count(_domains) > 1
	msg := sprintf("effective level %s is the least permissive across %s", [_effective_level, concat(", ", sort(_domains))])
}

_notes contains [2, "kind aggregate: level is aggregate (de-identified mart data only)"] if {
	_kind == "aggregate"
}

_notes contains [3, msg] if {
	_break_glass
	msg := sprintf("break-glass: clinician ETREAT overrides an active deny consent for patient %s; alert raised", [_patient])
}

_allow_reasons := array.concat(_grant_reasons, [note[1] | some note in sort(_notes)])

_deny_reasons := sort(_invalid) if {
	count(_invalid) > 0
} else := sort(_denials) if {
	count(_denials) > 0
} else := ["access denied: no rule granted access"]
