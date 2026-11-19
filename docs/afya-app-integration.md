# Afya app: connecting to the Data Lakehouse

How the Afya app finds a person by any of their numbers and shows their record through the Afya ID. Everything here is
built and tested (19 November 2026, synthetic data). Design and reasoning: the doc "Afya ID: one patient identifier
across the Data Lakehouse".

## 1. Sign in

The app signs people in with Keycloak, as the **public client `afya-app`** (authorization code with PKCE, S256). No
client secret: the app is a browser or mobile app.

| Setting | Laptop | Server (real-data mode) |
|---|---|---|
| Keycloak | `http://localhost:8080/realms/hdw` | `https://<host>:8443/realms/hdw` |
| API (through the gateway) | `http://localhost:9080` | `https://<host>:9443` |
| Client | `afya-app` | `afya-app` |
| Redirect URIs | `http://localhost:3000/*`, `afya://auth/callback` | add the app's real ones in `identity/keycloak/hdw-realm.json`, then run `keycloak-sync` |
| Scope to request | `openid user/*.rs` | the same |

In real-data mode every person signs in with a one-time code as well as a password. The access token lasts 5
minutes; refresh it before each call. The gateway accepts calls from the app's origin only:
`HDW_AFYA_APP_ORIGINS` in `.env` (comma-separated, default `http://localhost:3000`).

What a person may do depends on their Keycloak role, not on the app:

| Role | Find a person by | Sees |
|---|---|---|
| `clinician` | any identifier | the record, for their facility and with the patient's consent |
| `claims_officer` | SHA or insurance number only | cover, claims and coded clinical data |
| `data_steward` | any identifier | the records viewer (`/viewer`); not meant for the Afya app |
| others | refused | |

## 2. Every call carries

- `Authorization: Bearer <access token>`
- `X-Purpose-Of-Use`: `TREAT` (care), `HPAYMT` (claims), and so on. A call without one is refused.
- Optionally `X-Request-Id`, echoed back and written to the audit trail, so the app can trace a call.

## 3. Find a person

Send the identifier in a POST body, never in a URL (a GET with `identifier=` is refused):

```
POST /fhir/Patient/_search
Content-Type: application/x-www-form-urlencoded

identifier=national-id|12345678
```

| What the user typed | `identifier=` |
|---|---|
| Afya ID | `afya|AFY-7K3Q-9XW2-M8R` |
| National ID | `national-id|<number>` |
| Hospital patient number | `ehr-mrn|<number>` (one system per hospital system as more connect) |
| SHA number | `sha|<number>` |
| Insurance member number | `insurer/<insurer org id>|<number>`, e.g. `insurer/ORG-PAYA|MBR123` |
| An old warehouse patient ID | `legacy|P0012f51bef38` |

Spaces, dashes and letter case in the number do not matter. The full URIs (`https://afya.health/id/national-id`)
work as well as the short codes.

The answer is a FHIR searchset Bundle: `total` 1 with the Patient (its `id` is the Afya ID), or `total` 0. **"Not
found" is also the answer for a person the user may not see** (another facility, a consent refusal), so the app
cannot tell the two apart and should say "No patient found".

Limits: 30 lookups a minute per address (then `429`), and an alert goes to compliance when one person makes more than
20 lookups that find nobody in 15 minutes, or more than 100 in an hour.

## 4. Show the record

```
GET /api/v1/afya/AFY-7K3Q-9XW2-M8R/timeline              one dated list, newest first: easiest for a screen
GET /fhir/Patient/AFY-7K3Q-9XW2-M8R/$everything          the same as FHIR resources, paged (link "next")
```

Both take `_since=2026-01-01` (changes after a date), `_type=Encounter,Observation` (only some parts) and `_count`
(up to 1,000). Each part of the record is checked on its own (role, purpose, consent, sensitivity labels), so what
the user may not see is simply absent; `refused` in the timeline lists the parts they may not see at all.

A timeline event: `{"date": "2026-10-12T09:30:00+00:00", "kind": "Observation", "id": "…", "summary": "Haemoglobin",
"status": "final"}`. The `patient` field holds the Patient resource.

A merged Afya ID still works: it answers with the person it was merged into.

## 5. Errors

| Status | Means | The app should |
|---|---|---|
| 400 | a malformed identifier, unknown system, or a GET with an identifier | fix the request |
| 401 | no token, or it expired | refresh the token, or sign in again |
| 403 | the role or purpose does not allow this (the body's `issue` says why) | show "not permitted" |
| 404 | no person with that Afya ID | show "No patient found" |
| 429 | more than 30 lookups a minute | wait and retry |
| 503 | the policy engine or the audit trail is down: nothing is served unchecked | retry later |

## 6. Example (browser)

```js
const find = async (system, value) => {
  const r = await fetch(`${API}/fhir/Patient/_search`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token}`, 'X-Purpose-Of-Use': 'TREAT',
               'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ identifier: `${system}|${value}` }),
  });
  if (!r.ok) throw new Error(`${r.status}`);
  const bundle = await r.json();
  return bundle.total ? bundle.entry[0].resource : null;      // the Patient; .id is the Afya ID
};

const timeline = async (afyaId) => (await fetch(`${API}/api/v1/afya/${encodeURIComponent(afyaId)}/timeline`, {
  headers: { Authorization: `Bearer ${token}`, 'X-Purpose-Of-Use': 'TREAT' },
})).json();
```

The full API is described at `/docs` on the Data API (OpenAPI).

## Open before go-live

- The app's real redirect URIs and origin.
- Whether patients use the app too (a patient's token would carry their own Afya ID and the policy would limit them to
  it; not built).
