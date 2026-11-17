"""Token verification. Produces the `subject` block of the OPA input (docs/CONTRACT.md)."""
from dataclasses import dataclass, field

import jwt
from fastapi import Request
from starlette.concurrency import run_in_threadpool

from .config import Settings
from .errors import ApiError


@dataclass(frozen=True)
class Subject:
    id: str
    username: str | None
    roles: list[str]
    scopes: list[str]
    facility_ids: list[str] = field(default_factory=list)
    clearance: str = "N"
    sensitivity: list[str] = field(default_factory=list)
    org_id: str | None = None

    def for_policy(self) -> dict:
        return {"id": self.id, "roles": self.roles, "scopes": self.scopes, "facility_ids": self.facility_ids,
                "clearance": self.clearance, "sensitivity": self.sensitivity, "org_id": self.org_id}


def _as_list(v) -> list[str]:
    if v is None:
        return []
    return [str(x) for x in v] if isinstance(v, list) else [str(v)]


class Authenticator:
    def __init__(self, s: Settings):
        self.s = s
        self.jwks = None
        if s.oidc_jwks_url or s.oidc_issuer:
            # Keys are fetched on first use, so the API starts even while Keycloak is down.
            url = s.oidc_jwks_url or f"{s.oidc_issuer}/protocol/openid-connect/certs"
            self.jwks = jwt.PyJWKClient(url, cache_keys=True, lifespan=300)
        if s.auth_mode == "oidc" and self.jwks is None:
            raise RuntimeError("AUTH_MODE=oidc needs OIDC_ISSUER or OIDC_JWKS_URL")
        if s.auth_mode != "oidc" and not s.dev_jwt_secret:
            raise RuntimeError("AUTH_MODE=dev needs DEV_JWT_SECRET")

    async def subject(self, request: Request) -> Subject:
        header = request.headers.get("authorization", "")
        if not header.lower().startswith("bearer "):
            raise ApiError(401, "login", "A bearer token is required.")
        token = header[7:].strip()
        # oidc: Keycloak tokens (RS256) only. dev: local test tokens (HS256) and, when Keycloak is configured,
        # Keycloak tokens too, so service clients can use their real credentials on a laptop.
        try:
            alg = jwt.get_unverified_header(token).get("alg")
            if alg == "RS256" and self.jwks is not None:
                key = (await run_in_threadpool(self.jwks.get_signing_key_from_jwt, token)).key
                claims = jwt.decode(token, key, algorithms=["RS256"], audience=self.s.oidc_audience, issuer=self.s.oidc_issuer)
            elif alg == "HS256" and self.s.auth_mode != "oidc":
                claims = jwt.decode(token, self.s.dev_jwt_secret, algorithms=["HS256"],
                                    audience=self.s.oidc_audience, issuer=self.s.dev_jwt_issuer)
            else:
                raise jwt.InvalidAlgorithmError(f"signing algorithm {alg} is not accepted in {self.s.auth_mode} mode")
        except (jwt.PyJWTError, jwt.PyJWKClientError) as e:
            raise ApiError(401, "login", f"The token is not valid: {e}.") from None
        return Subject(
            id=str(claims.get("sub")),
            username=claims.get("preferred_username"),
            roles=_as_list((claims.get("realm_access") or {}).get("roles")),
            scopes=str(claims.get("scope", "")).split(),
            facility_ids=_as_list(claims.get("facility_ids")),
            clearance=str(claims.get("clearance") or "N"),
            sensitivity=_as_list(claims.get("sensitivity")),
            org_id=claims.get("org_id"),
        )
