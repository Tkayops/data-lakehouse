# Identity (Keycloak realm `hdw`)

Keycloak runs in the `identity` profile (`compose/identity.yml`) together with APISIX and the shared
metadata database `meta-db`.

```sh
COMPOSE_PROFILES=core,identity docker compose up -d
```

| What | Where |
|---|---|
| Admin console | http://localhost:8080/admin (user `admin`, password `KEYCLOAK_ADMIN_PASSWORD`) |
| Issuer | `http://localhost:8080/realms/hdw` (set by `HDW_KEYCLOAK_PUBLIC_URL`) |
| Discovery inside the network | `http://keycloak:8080/realms/hdw/.well-known/openid-configuration` |
| JWKS inside the network | `http://keycloak:8080/realms/hdw/protocol/openid-connect/certs` |

`KC_HOSTNAME` fixes the issuer to the public URL for every token, including ones fetched from inside
the Docker network, and `KC_HOSTNAME_BACKCHANNEL_DYNAMIC` keeps the token/JWKS/userinfo endpoints
reachable at `http://keycloak:8080`. Services that validate tokens must expect that issuer.

## What the realm file sets up

`keycloak/hdw-realm.json` is imported on first start (`start-dev --import-realm`). Keycloak skips
the import when the realm already exists, so after editing the file delete the `hdw` realm in the
admin console (*Realm settings → Action → Delete*) and run `docker compose restart keycloak`.
(Removing the meta-db volume also works but wipes Airflow's and Superset's metadata too.)

- **Realm roles:** clinician, claims_officer, finance_analyst, sales_analyst, procurement_officer,
  executive, data_scientist, partner, auditor, data_engineer.
- **Clients**
  - `hdw-api`: bearer-only resource server. Nobody logs in with it; it is the `aud` of API tokens.
  - `hdw-portal`: public client, Authorization Code + PKCE (S256). Default scope `hdw-api-claims`
    adds the `hdw-api` audience and the `facility_ids`, `clearance`, `sensitivity`, `org_id` claims.
    Optional scopes: SMART v2 `user/*.rs`, `user/{Patient,Encounter,Condition,Claim,Coverage,Invoice,SupplyRequest}.rs`
    and dataset scopes `hdw/*.read`, `hdw/<schema>.read` (one per warehouse schema), `hdw/audit.read`.
    A client may request any optional scope; the API and OPA decide what a role may actually do.
  - `superset`: confidential client for Superset login. Its userinfo carries a `realm_roles` claim.
- **User profile:** `facility_ids`, `clearance` (N/R/V), `sensitivity` and `org_id` are declared
  attributes that only admins can view or edit, so users cannot raise their own access.
- **Dev users:** one per role, named `dev.<role>` (for example `dev.clinician`: facility F001,
  clearance R; `dev.partner`: org ORG-HIE1). No dev user carries `sensitivity` tags; add some in the
  admin console to test sensitive-data rules.

### DEV ONLY: direct access grants on `hdw-portal`

`hdw-portal` has *Direct access grants* (the password grant) switched on so scripts and tests can get
a token without a browser. This exists for local development only:

```sh
set -a; . identity/keycloak/dev-users.env; set +a
curl -s http://localhost:8080/realms/hdw/protocol/openid-connect/token \
  -d grant_type=password -d client_id=hdw-portal \
  -d "username=$HDW_DEV_USER_CLINICIAN" -d "password=$HDW_DEV_PASSWORD_CLINICIAN" \
  -d "scope=openid user/*.rs hdw/clinical_inpatient.read"
```

### Dev passwords

The dev users' passwords are random and live only in `keycloak/dev-users.env`, which `scripts/init-env.sh`
generates and `.gitignore` excludes. `hdw-realm.json` holds `${HDW_DEV_PASSWORD_*}` placeholders that Keycloak
fills from that file on its first realm import. Never reuse these passwords. To rotate them, edit the file and
re-import the realm (or change them in the Keycloak admin console).

### Secrets passed in at import time

`hdw-realm.json` contains the placeholder `${SUPERSET_OAUTH_CLIENT_SECRET}` for the `superset`
client secret. Keycloak resolves it from its container environment during import; compose passes the
same variable to Keycloak and Superset. Set it in `.env`; the DEV ONLY default is in
`compose/identity.yml`.

| Variable | Used for |
|---|---|
| `KEYCLOAK_ADMIN_USER` / `KEYCLOAK_ADMIN_PASSWORD` | bootstrap admin of the master realm |
| `KEYCLOAK_DB_PASSWORD` | Keycloak's login on meta-db |
| `META_DB_PASSWORD` | meta-db superuser |
| `SUPERSET_OAUTH_CLIENT_SECRET` | `superset` client secret |
| `HDW_KEYCLOAK_PUBLIC_URL` | issuer / browser URL (default `http://localhost:8080`) |

## Production changes

- Run `start --optimized` (a built image), not `start-dev`; terminate TLS and set `KC_HOSTNAME` to the
  HTTPS URL; set `sslRequired` to `all`.
- Turn **off** direct access grants on `hdw-portal`; set its redirect URIs and web origins to the
  real portal origin only.
- Do not import dev users or this file's passwords. Manage the realm with a pipeline
  (`kc.sh import` or keycloak-config-cli) and put user attributes under an identity-governance process.
- Every secret from a secret store; rotate the `superset` client secret and the admin password.
- Require MFA (at least for clinician, partner, data_engineer), keep brute-force protection, and ship
  login and admin events to the SIEM.
- Use a dedicated, backed-up Postgres (not the shared dev meta-db) and run at least two replicas.
