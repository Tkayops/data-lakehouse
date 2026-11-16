# Gateway (APISIX, standalone)

APISIX runs in the `identity` profile (`compose/identity.yml`) in standalone, file-driven mode:
no etcd and no Admin API. `apisix/config.yaml` is the node configuration; `apisix/apisix.yaml` holds
the routes and must end with `#END` or APISIX ignores it.

```sh
COMPOSE_PROFILES=core,identity docker compose up -d
curl -i http://localhost:9080/health
```

| Route | Upstream | Auth | Plugins |
|---|---|---|---|
| `/fhir`, `/fhir/*` | `api:8000` | Keycloak bearer token | request-id, openid-connect, limit-count |
| `/api/*` | `api:8000` | Keycloak bearer token | request-id, openid-connect, limit-count |
| `/fhir/metadata`, `/fhir/.well-known/smart-configuration` | `api:8000` | none (SMART discovery) | request-id, limit-count |
| `/health` | `api:8000` | none | request-id |

- **openid-connect:** `bearer_only`, verified locally against the JWKS from
  `http://keycloak:8080/realms/hdw/.well-known/openid-configuration` (`use_jwks`, RS256 only).
  The token's issuer must be `HDW_OIDC_ISSUER` (derived from `HDW_KEYCLOAK_PUBLIC_URL` in compose)
  and its `aud` must contain `hdw-api`. No userinfo, ID-token or access-token headers are added; the
  API re-validates the original `Authorization` header itself and applies roles, scopes and OPA policy.
- **limit-count:** 600 requests per minute per client IP, shared by `/fhir` and `/api`; answers 429.
- **request-id:** sets `X-Request-Id` (kept if the client sent one) and returns it in the response.

APISIX checks `apisix.yaml` for changes every second, but a single-file bind mount may not see an
editor's replace-on-save; run `docker compose restart apisix` after editing. Readiness is
`/status/ready` on `127.0.0.1:7085` inside the container (used by the health check).

## Production changes

- Terminate TLS at APISIX (or in front of it) and redirect HTTP to HTTPS.
- Behind a load balancer, configure `real-ip` / `trusted_addresses` so the rate limit keys on the
  real client address, and move `limit-count` to `policy: redis` so all replicas share counters.
- Set `HDW_OIDC_ISSUER` / the discovery URL to the production Keycloak (HTTPS) and keep RS256 only.
- Add a `cors` plugin limited to the portal origin if the portal calls the API from the browser.
- Keep the Admin API off; ship the route file through CI (or use the APISIX Ingress Controller on
  Kubernetes) and add the `prometheus` plugin for metrics.
