# Access-control policy (OPA)

Package `hdw.authz` decides every Data API request. Input and output shapes are
defined in [`docs/CONTRACT.md`](../docs/CONTRACT.md), section "Policy decision (OPA)".

| File | Contents |
|---|---|
| `hdw/authz.rego` | The policy (Rego v1). Exposes `decision` (and a convenience boolean `allow`). |
| `hdw/data.json` | Role matrix and purposes, level ranks, mask tags per level, confidentiality ranks, domain list. Loaded as `data.hdw`. |
| `hdw/authz_test.rego` | Unit tests (`opa test`). |

Tested with **OPA 1.22.2** (`openpolicyagent/opa:1.22.2-static`, and the official
`opa_linux_amd64_static` v1.22.2 release binary).

## How the API calls it

```
POST http://opa:8181/v1/data/hdw/authz/decision
{"input": {"subject": {...}, "action": "read", "purpose": "TREAT", "resource": {...}, "consents": [...]}}
```

The response is `{"result": <decision>}`. `decision` is defined for every input,
including empty or malformed ones, so `result` is always present. The API should
still treat a missing `result`, an HTTP error, or anything other than
`"allow": true` as a denial. On allow it applies `mask_tags` and turns
`row_filter` into the `SET LOCAL app.*` settings.

Serve the directory (not `hdw/`) so `data.json` lands at `data.hdw`, and skip the tests:

```
opa run --server --addr :8181 --ignore '*_test.rego' /policy
```

## What the policy checks

Every check that fails adds a human-readable reason (prefixed with the check name,
e.g. `scope missing: ...`). A denial has the fixed shape
`{"allow": false, "level": "none", "reasons": [...], "mask_tags": [], "row_filter": null, "alerts": []}`.

1. **Request validation.** `purpose` must be present. `action` must be `read` or `search`.
   `resource.kind` must be `fhir`, `dataset`, `aggregate` or `audit`. Kind `fhir` needs a
   `resource.type`. Domains must be known and non-empty. Domain `audit` is only valid
   with kind `audit`; kind `audit` with no domains means `["audit"]`. If validation
   fails, only the validation reasons are reported.
2. **Purpose.** Only roles whose purposes include the request purpose count. Unknown
   roles, such as Keycloak defaults, are ignored.
3. **Level.** For each domain, the most permissive level across the qualifying roles is used.
   Across domains, the least permissive wins. If any domain is `none`, the request is denied.
   Order: `full > care_team > own > consent > coded > masked > deidentified > aggregate > none`.
4. **Scopes.**
   - `fhir` needs `user/<Type>.<perms>` or `user/*.<perms>`, where `<perms>` is an ordered
     SMART v2 subset of `cruds` containing `r` (read) or `s` (search). It also accepts
     SMART v1 `user/<Type>.read` and `user/*.read` for both actions.
   - `dataset` needs `hdw/<domain>.read` or `hdw/*.read` for every domain.
   - `aggregate` needs `hdw/mart.read` or `hdw/*.read`.
   - `audit` needs `hdw/audit.read`; `hdw/*.read` does not grant it.
5. **Aggregate.** Kind `aggregate` is allowed when every domain has a level other than
   `none`. It returns level `aggregate` with no mask tags and no row restriction. Other
   kinds whose effective level is `aggregate` are denied ("aggregate access only").
6. **Row restrictions.**
   - `care_team` requires `subject.facility_ids` and sets `row_filter.facility_ids`.
   - `own` sets `payer_org = subject.org_id`.
   - `consent` sets `consent_permit_org = subject.org_id`.
   - `own` and `consent` require `org_id`.
7. **Consent.** This runs only for single-patient requests (`resource.patient`) and only
   counts consents that are `active`, cover now, and match the purpose and actor.
   - An applicable `deny` consent denies the request. The exception is break-glass: a
     `clinician` with purpose `ETREAT` is allowed, with alert `break_glass` and
     `row_filter.break_glass = true`.
   - Consent-level (partner) access to a patient needs an applicable `permit` consent
     whose actor list contains `subject.org_id`.
8. **Labels.** This runs only when `resource.labels` is present. Confidentiality must not
   exceed `subject.clearance`, which defaults to `N` (order N < R < V). Every record
   sensitivity tag must be in `subject.sensitivity`. Break-glass does not override labels.
9. **Mask tags.** Mask tags come from the returned level:
   - `coded`: free_text, phone, email, address.
   - `masked`: name, national_id, phone, email, address, birth_date, free_text.
   - `deidentified`: the masked tags plus patient_id.
   - Every other level: none.

### Interpretation choices

- **Mixed levels across domains.** The returned `level` and `mask_tags` follow the least
  permissive domain. The row restrictions (and their facility/org requirements) are
  applied for every requested domain's level. For example, a partner reading
  `core` + `claims` gets level `consent` with both `consent_permit_org` and
  `payer_org` set.
- **Consent periods.** A date-only `start` begins at 00:00Z. A date-only `end` covers
  that whole day (UTC). `end: null` or a missing period means open-ended. An
  unparseable period never makes a `permit` count, and never stops a `deny`
  from applying.
- **Missing consent data.** A partner single-patient request with no `consents` is
  denied, because no permit is found.
- **Break-glass.** It is set only when an applicable deny consent is actually
  overridden. An `ETREAT` search without a patient has `break_glass: false`.
- **Clearance codes.** An unknown or missing subject clearance is treated as `N`. An
  unknown record confidentiality code is denied.
- **Scopes.** Scopes may also arrive as one space-separated string, the raw `scope`
  claim. `hdw/clinical.read`, used in the contract's token example, covers both
  clinical domains via `dataset_scope_aliases` in `data.json`. Delete that key to
  require per-domain scopes only.

## Running the checks

From the repository root:

```
opa fmt --diff --fail policy/
opa check --strict policy/
opa test -v policy/
```

Or with Docker:

```
docker run --rm -v "$PWD/policy":/policy:ro openpolicyagent/opa:1.22.2-static test -v /policy
```

Tests pin the clock with `with time.now_ns as ...` (2026-06-15T12:00:00Z), so
consent-period tests do not drift.
