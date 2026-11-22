# Access grants and patient data validation

Built on 20 November 2026 (synthetic data). Migration `040_access_validation.sql`; API modules `api/app/access.py` and
`api/app/validation.py`; screens in the records viewer (`/viewer`).

## What this adds

| You want to | Use |
|---|---|
| Give a person or an organisation access to some endpoints, at a chosen level, for a chosen time | **Access grants** (section 1) |
| See a person with their identity, and exactly as research sees them | The viewer's **Look up a person** tab (already there): both views side by side |
| See a person's whole journey | The same tab: every visit, result, prescription and bill as one dated list, once identified and once de-identified |
| Check that a person's data is the same in the source, the curated tables and the FHIR output, and record that you checked | **Validate data** (section 2) |

## 1. Access grants

A grant says: *this person (or organisation) may use these endpoints, at this level, for these purposes, until this date.*

**Who can manage grants.** Only the Keycloak realm role `access_admin`. It has no access to patient data itself, so the
person who gives access cannot read the records with that role. An administrator cannot grant access to themselves.

**It does not bypass the policy engine.** On every request the API loads the caller's active grants and passes the ones that
cover the endpoint to OPA beside the token's roles. OPA decides as it does for a role: the purpose of use, the level per
domain, the SMART scope and the patient's consent. Records labelled restricted (R or V) or sensitive (HIV, mental health,
substance use) stay hidden from a grantee, because a grant carries no clearance. A grant gives no bulk export and no
identifier lookup.

### Levels (how much of the person is shown)

| Level | The grantee sees |
|---|---|
| `full` | Identified: names, contact details, national ID, every field |
| `coded` | Identified, without contact details, addresses or free text |
| `masked` | No direct identifiers; the person ID remains |
| `deidentified` | Research IDs only: what research sees |
| `aggregate` | Summary figures (the mart views) only, never individual records |
| `consent` | Identified, but only patients who consented to the grantee's organisation. Organisations only |

### Endpoints a grant can name

`fhir:<ResourceType>` (for example `fhir:Patient`, `fhir:Observation`), `fhir:*`, `dataset:<domain>` (for example
`dataset:claims`), `dataset:*`, `aggregate`, `audit`. The live list is `GET /api/v1/access/endpoints`.
`aggregate` level may only be given on the `aggregate` endpoint.

### Purposes

`TREAT`, `HPAYMT`, `HOPERAT`, `HRESCH`. A request with any other purpose is refused for that grant. `ETREAT` (emergency
override) is for clinicians through break-glass and cannot be granted.

### Matching the grantee

A person is matched by their Keycloak user id **or** username. An organisation is matched by the `org_id` claim on their token
(the same claim partners already carry). A grant to an organisation applies to every signed-in user whose token names it.

### Using it

In the viewer, sign in as an access administrator and open **Access grants**: pick the grantee, level, endpoints and purposes,
give a reason and an end date, and press **Grant access**. The list below shows every grant and a **Revoke** button.

Or through the API (`Authorization: Bearer <token of an access_admin>`):

```
POST /api/v1/access/grants
{"grantee_type": "organisation", "grantee_id": "ORG-PAYA", "label": "Payer Alpha claims review",
 "endpoints": ["fhir:Claim", "fhir:Coverage"], "level": "consent", "purposes": ["HPAYMT"],
 "expires_in_days": 90, "reason": "Contract 2026-114"}

GET  /api/v1/access/grants?state=active&grantee_id=ORG-PAYA
POST /api/v1/access/grants/12/revoke     {"reason": "Contract ended"}
GET  /api/v1/access/mine                 what the signed-in caller holds (any caller)
```

### Rules the API enforces

- A grant has an end date, at most 365 days away. Renew it before it ends.
- A reason of 3 to 500 characters, kept with the grant and in the audit trail.
- Grants are never deleted: a revoked grant stays in the list with who revoked it and why.
- A revoke takes effect at once on the API that handled it and within `GRANT_CACHE_TTL_S` (default 10 seconds) on any other.
- Every create, revoke, list and denied attempt is an audit event, and every request decided by a grant names it in the
  audit reasons (`role grant:12 grants deidentified on core for HRESCH`).
- The steward's "research view" ignores the steward's own grants, so it shows exactly what research sees.

## 2. Validating patient data

For one person, the API compares three layers:

| Layer | What it is |
|---|---|
| **Source** | The rows the demo EHR and SIMBIS landed in staging, normalised the way the build does it |
| **Curated** | `core.patient`, what the build published |
| **FHIR** | The Patient this API returns, identified |

It compares given name, family name, date of birth, sex, phone, email, address, city, home facility and national ID (the
national ID is compared but never shown, only whether it matches), and the number of encounters in staging, in core and in FHIR.

### The queue

`GET /api/v1/validation/queue` lists the people whose layers disagree:

| Kind | Meaning | What to do |
|---|---|---|
| **Build error** | The record the build used differs from the curated one | A fault in the build or a mapping: fix and rebuild |
| **Conflict** | Two source systems disagree about the person | Decide which is right; correct it at the source |
| **No source** | A curated person with no source row | Find out where they came from |

A person stays "open" until a steward records a decision, and re-opens if the curated record is rewritten afterwards.

### Recording a decision

In the viewer, sign in as a data steward, open **Validate data**, load the queue (give a reason), press **Compare**, and record
**Verified**, **Discrepancy** or **Needs a fix at the source**, with the fields flagged and a note. Decisions are appended to
`validation.review` and never edited or deleted; the latest one is the person's current verdict, and the earlier ones are listed
under the comparison.

```
GET  /api/v1/validation/patient/{afya-id}/compare
GET  /api/v1/validation/patient/{afya-id}/reviews
POST /api/v1/validation/patient/{afya-id}/verdict
     {"verdict": "discrepancy", "fields": ["birth_date"], "note": "SIMBIS has 1990, EHR has 1991; registration desk to confirm"}
```

Data stewards only; every call carries a reason (`X-Access-Reason`), is alerted as a steward opening a record, and is audited.

## 3. Identified, de-identified and the journey

Already in the viewer's **Look up a person** tab (`GET /api/v1/afya/{afya-id}/timeline`, and with the header `X-View: research` for
the research view). Find a person by Afya ID, national ID, hospital number, SHA number or insurance number, and see:

- the **identified** person and journey as care sees it (each visit with its clinic and status), and
- the **de-identified** person and journey exactly as research sees it, with every record research cannot see marked as withheld
  (a patient's refusal or a sensitivity label).

A **Show** filter above the two lists narrows the journey to one kind of record (visits, results, prescriptions, bills) and
shows how many there are and the dates they span. The reason you type is kept for every tab of the viewer.

Other readers get the level their grants or roles give them, on the same endpoints.

## Tests

| Suite | Command | Covers |
|---|---|---|
| Policy | `docker run --rm -v "$PWD/policy:/policy:ro" openpolicyagent/opa:1.22.2 test /policy` | 145 tests, 15 of them for grants |
| API unit | `pytest api/tests/test_unit.py` | grant matching, expiry, forged grant roles, the FHIR field comparison |
| API integration | `docker compose --profile core run --rm -e TEST_ADMIN_DSN=postgresql://postgres:<pw>@warehouse:5432/hdw api pytest -q tests/test_access_validation.py` | 15 tests against the live API and database; builds and removes its own test people, needs no demo data |

## Deploying

1. Pull this branch and run the migrations: `docker compose --profile core up -d migrate` (adds migration 040).
2. Rebuild and restart the API and OPA so they load the new code and policy:
   `docker compose --profile core up -d --build api opa`.
3. Keycloak: add the realm role `access_admin` (it is in `identity/keycloak/hdw-realm.json`; on a running Keycloak run
   `keycloak-sync`, or create the role by hand), then assign it to the people who manage access.
4. Nothing else changes: with no grants and no `access_admin`, every request is decided exactly as before.
