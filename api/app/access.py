"""Access grants (migration 040): who may use which API endpoint, at what privilege level, for what purpose, until when.

A grant gives a person (matched by Keycloak user id or username) or an organisation (the token's org_id) access to
named endpoints at one privilege level. It does NOT bypass the policy engine: on every request the API loads the
caller's active grants, keeps the ones that cover the endpoint being called, and hands them to OPA as extra role-shaped
entries ("grant:<id>") with the caller's token roles. OPA then decides exactly as it would for a role: purpose, level
per domain, SMART scope, consent. A grant carries no export or identifier-lookup right and no clearance, so records
labelled restricted stay hidden. Revoking a grant stops it at once in the process that revoked it and within
`grant_cache_ttl_s` seconds elsewhere.

    GET  /api/v1/access/mine                   what the caller holds (any signed-in caller)
    GET  /api/v1/access/endpoints              the grantable endpoints, levels and purposes   (access_admin)
    GET  /api/v1/access/grants                 list grants; ?grantee_id= &state=active|expired|revoked|all
    POST /api/v1/access/grants                 create a grant
    POST /api/v1/access/grants/{id}/revoke     revoke one, with a reason

Managing grants is the role `access_admin` (a Keycloak realm role). It carries no data access of its own.
"""
import json
import re
from datetime import datetime, timedelta, timezone

import asyncpg
from fastapi import Request

from . import fhir
from .errors import ApiError

# Privilege levels a grant may give, with what the person is shown. The names are the policy engine's access levels.
LEVELS = {
    "full": "Identified: names, contact details and national ID, every field of the record.",
    "coded": "Identified without contact details, addresses or free text.",
    "masked": "No direct identifiers (name, national ID, contact, exact birth date, free text); the person ID remains.",
    "deidentified": "Research IDs only: no direct identifiers and no person ID, the view research uses.",
    "aggregate": "Summary figures only (the mart views), never individual records.",
    "consent": "Identified, but only for patients who consented to the grantee's organisation. Organisations only.",
}
# Purposes of use a grant may name. ETREAT (emergency override) is for clinicians through break-glass, never a grant.
PURPOSES = {
    "TREAT": "Treatment", "HPAYMT": "Payment and claims", "HOPERAT": "Healthcare operations", "HRESCH": "Research",
}
MAX_DAYS = 365
GRANT_PREFIX = "grant:"
_GRANTEE = re.compile(r"^[A-Za-z0-9._@:-]{1,100}$")
_FIELDS = "id, grantee_type, grantee_id, label, endpoints, level, purposes, expires_at, created_by, created_at, " \
          "created_reason, revoked_at, revoked_by, revoked_reason"


# Matching (pure) ----------------------------------------------------------------------------------------------------
def endpoint_names(domains: list[str], fhir_types: list[str]) -> list[str]:
    """Every endpoint name a grant may list."""
    return (["aggregate", "audit", "fhir:*", "dataset:*"] + [f"fhir:{t}" for t in sorted(fhir_types)]
            + [f"dataset:{d}" for d in sorted(domains) if d != "audit"])


def covers(endpoints: list[str], kind: str, rtype: str, domains: list[str]) -> bool:
    """Does a grant listing these endpoints cover a request of this kind, FHIR type and domains?"""
    have = set(endpoints)
    if kind == "fhir":
        return "fhir:*" in have or f"fhir:{rtype}" in have
    if kind == "dataset":
        return bool(domains) and all("dataset:*" in have or f"dataset:{d}" in have for d in domains)
    if kind == "aggregate":
        return "aggregate" in have
    if kind == "audit":
        return "audit" in have
    return False


def scopes_for(kind: str, rtype: str, domains: list[str]) -> list[str]:
    """The SMART or dataset scope the policy engine wants for this request: a grant stands in for the token's scopes."""
    if kind == "fhir":
        return [f"user/{rtype}.rs"]
    if kind == "dataset":
        return [f"hdw/{d}.read" for d in domains]
    return ["hdw/mart.read"] if kind == "aggregate" else ["hdw/audit.read"]


def apply_grants(subject: dict, grants: list[dict], kind: str, rtype: str, domains: list[str], now=None):
    """Returns (subject for the policy input, grant configs for input.grants, ids of the grants that apply).

    The token's own roles stay. Any "grant:" role in the token is dropped (only the API may name a grant), and one
    entry per covering, unexpired grant is added to the roles and to input.grants."""
    now = now or datetime.now(timezone.utc)
    out = dict(subject)
    out["roles"] = [r for r in subject.get("roles", []) if not r.startswith(GRANT_PREFIX)]
    cfgs, ids, scopes = {}, [], set(subject.get("scopes", []))
    for g in grants:
        exp = g["expires_at"]
        exp = datetime.fromisoformat(exp) if isinstance(exp, str) else exp
        if exp <= now or not covers(g["endpoints"], kind, rtype, domains):
            continue
        name = f"{GRANT_PREFIX}{g['id']}"
        cfgs[name] = {"purposes": list(g["purposes"]), "levels": {d: g["level"] for d in domains}}
        out["roles"].append(name)
        scopes.update(scopes_for(kind, rtype, domains))
        ids.append(g["id"])
    out["scopes"] = sorted(scopes)
    return out, cfgs, ids


# Loading ------------------------------------------------------------------------------------------------------------
def principals(subject) -> list[tuple[str, str]]:
    """The (type, id) pairs a caller's grants may be filed under."""
    out = [("user", subject.id)] if subject.id else []
    if subject.username and subject.username != subject.id:
        out.append(("user", subject.username))
    if subject.org_id:
        out.append(("organisation", subject.org_id))
    return out


def _row(r) -> dict:
    d = dict(r)
    for k in ("expires_at", "created_at", "revoked_at"):
        if d.get(k) is not None:
            d[k] = d[k].isoformat()
    d["endpoints"], d["purposes"] = list(d["endpoints"]), list(d["purposes"])
    return d


async def load_grants(request: Request, subject, ttl: int) -> list[dict]:
    """The caller's unrevoked grants (expired ones are filtered by apply_grants), cached for a few seconds per grantee.
    Grants only ever add access, so when the table does not exist yet (the API started before migration 040) the
    answer is 'none', not an error."""
    cache, db, out = request.app.state.cache, request.app.state.db, []
    for gtype, gid in principals(subject):
        key = f"grants:{gtype}:{gid}"
        cached = await cache.get(key)
        if cached is None:
            try:
                async with db.pool.acquire() as conn:
                    rows = await conn.fetch(
                        f"SELECT {_FIELDS} FROM access.access_grant WHERE grantee_type = $1 AND grantee_id = $2 "
                        "AND revoked_at IS NULL AND expires_at > now()", gtype, gid)
            except asyncpg.UndefinedTableError:
                return []
            cached = json.dumps([_row(r) for r in rows])
            await cache.set(key, cached, ex=ttl)
        out += json.loads(cached)
    return out


# Endpoints ----------------------------------------------------------------------------------------------------------
def register(app, *, context, audit, respond, Denied, grant_ttl):
    async def admin_only(request: Request, ctx):
        if "access_admin" not in (ctx.subject.roles if ctx.subject else []):
            reasons = ["access grants are managed by access administrators only (role access_admin)"]
            await audit(request, ctx, "denied", kind="access", rtype="AccessGrant", reasons=reasons)
            raise Denied(reasons)

    async def catalogue(request: Request) -> list[str]:
        await request.app.state.db.refresh_catalogue()
        domains = {d.domain for d in request.app.state.db.catalogue.values()} | \
                  {x for t in fhir.FHIR_TYPES.values() for x in t.domains({})}
        return endpoint_names(sorted(domains), list(fhir.FHIR_TYPES))

    def parse_expiry(body: dict) -> datetime:
        now = datetime.now(timezone.utc)
        if body.get("expires_in_days") is not None:
            try:
                days = int(body["expires_in_days"])
            except (TypeError, ValueError):
                raise ApiError(400, "invalid", "expires_in_days must be a whole number.") from None
            exp = now + timedelta(days=days)
        elif body.get("expires_at"):
            try:
                exp = datetime.fromisoformat(str(body["expires_at"]).replace("Z", "+00:00"))
            except ValueError:
                raise ApiError(400, "invalid", "expires_at must be a date or timestamp, e.g. 2027-03-31.") from None
            if exp.tzinfo is None:
                exp = exp.replace(tzinfo=timezone.utc)
        else:
            raise ApiError(400, "invalid", "A grant needs an end: send expires_in_days or expires_at.")
        if exp <= now:
            raise ApiError(400, "invalid", "The grant would already have ended.")
        if exp > now + timedelta(days=MAX_DAYS):
            raise ApiError(400, "invalid", f"A grant lasts at most {MAX_DAYS} days; renew it before it ends.")
        return exp

    @app.get("/api/v1/access/mine", tags=["access"])
    async def mine(request: Request):
        """What the caller holds: their token roles and every active grant, with what each opens."""
        ctx = await context(request)
        grants = await load_grants(request, ctx.subject, grant_ttl)
        now = datetime.now(timezone.utc)
        live = [g for g in grants if datetime.fromisoformat(g["expires_at"]) > now]
        return respond({"subject": ctx.subject.username or ctx.subject.id, "roles": ctx.subject.roles,
                        "organisation": ctx.subject.org_id,
                        "grants": [{k: g[k] for k in ("id", "label", "endpoints", "level", "purposes", "expires_at")} for g in live]})

    @app.get("/api/v1/access/endpoints", tags=["access"])
    async def endpoints(request: Request):
        ctx = await context(request)
        await admin_only(request, ctx)
        return respond({"endpoints": await catalogue(request),
                        "levels": [{"level": k, "meaning": v} for k, v in LEVELS.items()],
                        "purposes": [{"purpose": k, "meaning": v} for k, v in PURPOSES.items()],
                        "max_days": MAX_DAYS})

    @app.get("/api/v1/access/grants", tags=["access"])
    async def list_grants(request: Request):
        ctx = await context(request)
        await admin_only(request, ctx)
        q = request.query_params
        where, args = [], []
        if q.get("grantee_id"):
            args.append(q["grantee_id"])
            where.append(f"grantee_id = ${len(args)}")
        state = q.get("state", "active")
        where.append({"active": "revoked_at IS NULL AND expires_at > now()", "expired": "revoked_at IS NULL AND expires_at <= now()",
                      "revoked": "revoked_at IS NOT NULL", "all": "true"}.get(state) or "false")
        if state not in ("active", "expired", "revoked", "all"):
            raise ApiError(400, "invalid", "state must be active, expired, revoked or all.")
        limit = max(1, min(int(q.get("limit", 100)), 500))
        async with request.app.state.db.pool.acquire() as conn:
            rows = await conn.fetch(f"SELECT {_FIELDS} FROM access.access_grant WHERE {' AND '.join(where)} "
                                    f"ORDER BY created_at DESC LIMIT {limit}", *args)
        await audit(request, ctx, "success", kind="access", rtype="AccessGrant", count=len(rows),
                    reasons=[f"grants listed: state={state}" + (f", grantee={q['grantee_id']}" if q.get("grantee_id") else "")])
        return respond({"count": len(rows), "grants": [_row(r) for r in rows]})

    @app.post("/api/v1/access/grants", tags=["access"], status_code=201)
    async def create_grant(request: Request):
        """Body: {grantee_type: user|organisation, grantee_id, label?, endpoints: [...], level, purposes: [...],
        expires_in_days | expires_at, reason}. The caller cannot grant to themselves."""
        ctx = await context(request)
        await admin_only(request, ctx)
        try:
            body = await request.json()
        except ValueError:
            raise ApiError(400, "invalid", "Send a JSON body.") from None
        if not isinstance(body, dict):
            raise ApiError(400, "invalid", "Send a JSON object.")
        gtype, gid = body.get("grantee_type"), str(body.get("grantee_id") or "")
        if gtype not in ("user", "organisation"):
            raise ApiError(400, "invalid", "grantee_type must be user or organisation.")
        if not _GRANTEE.match(gid):
            raise ApiError(400, "invalid", "grantee_id: letters, digits and . _ @ : - only, up to 100 characters.")
        if gtype == "user" and gid in {ctx.subject.id, ctx.subject.username}:
            raise ApiError(400, "invalid", "You cannot grant access to yourself.")
        eps = body.get("endpoints")
        known = await catalogue(request)
        if not isinstance(eps, list) or not eps or not all(isinstance(e, str) for e in eps):
            raise ApiError(400, "invalid", "endpoints: a list of endpoint names (see GET /api/v1/access/endpoints).")
        bad = sorted(set(eps) - set(known))
        if bad:
            raise ApiError(400, "invalid", f"Unknown endpoint(s): {', '.join(bad)}.")
        eps = sorted(set(eps))
        level = body.get("level")
        if level not in LEVELS:
            raise ApiError(400, "invalid", f"level must be one of {', '.join(LEVELS)}.")
        if level == "consent" and gtype != "organisation":
            raise ApiError(400, "invalid", "consent level is for organisations: it needs the organisation's id on the token.")
        if level == "aggregate" and eps != ["aggregate"]:
            raise ApiError(400, "invalid", "aggregate level opens summary figures only: list the endpoint 'aggregate' and nothing else.")
        purposes = body.get("purposes")
        if not isinstance(purposes, list) or not purposes or not set(purposes) <= set(PURPOSES):
            raise ApiError(400, "invalid", f"purposes: one or more of {', '.join(PURPOSES)}.")
        purposes = sorted(set(purposes))
        reason = str(body.get("reason") or "").strip()
        if not 3 <= len(reason) <= 500:
            raise ApiError(400, "invalid", "reason: say why, 3 to 500 characters (it goes into the audit trail).")
        label = str(body.get("label") or "").strip()[:200]
        expires = parse_expiry(body)
        who = ctx.subject.username or ctx.subject.id
        async with request.app.state.db.pool.acquire() as conn:
            dup = await conn.fetchval(
                "SELECT id FROM access.access_grant WHERE grantee_type = $1 AND grantee_id = $2 AND endpoints = $3 "
                "AND level = $4 AND purposes = $5 AND revoked_at IS NULL AND expires_at > now()",
                gtype, gid, eps, level, purposes)
            if dup:
                raise ApiError(409, "conflict", f"An identical active grant already exists (number {dup}).")
            row = await conn.fetchrow(
                f"INSERT INTO access.access_grant (grantee_type, grantee_id, label, endpoints, level, purposes, expires_at, "
                f"created_by, created_reason) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) RETURNING {_FIELDS}",
                gtype, gid, label, eps, level, purposes, expires, who, reason)
        await request.app.state.cache.delete(f"grants:{gtype}:{gid}")
        await audit(request, ctx, "success", kind="access", rtype="AccessGrant",
                    reasons=[f"grant {row['id']} created for {gtype} {gid}: {level} on {', '.join(eps)} for "
                             f"{', '.join(purposes)} until {expires.date()}", f"reason: {reason}"])
        return respond(_row(row), 201)

    @app.post("/api/v1/access/grants/{grant_id}/revoke", tags=["access"])
    async def revoke_grant(grant_id: int, request: Request):
        ctx = await context(request)
        await admin_only(request, ctx)
        try:
            body = await request.json()
        except ValueError:
            body = {}
        reason = str((body or {}).get("reason") or "").strip()
        if not 3 <= len(reason) <= 500:
            raise ApiError(400, "invalid", 'Send {"reason": "..."}: why the grant is withdrawn, 3 to 500 characters.')
        who = ctx.subject.username or ctx.subject.id
        async with request.app.state.db.pool.acquire() as conn:
            row = await conn.fetchrow(
                f"UPDATE access.access_grant SET revoked_at = now(), revoked_by = $2, revoked_reason = $3 "
                f"WHERE id = $1 AND revoked_at IS NULL RETURNING {_FIELDS}", grant_id, who, reason)
        if row is None:
            raise ApiError(404, "not-found", "No unrevoked grant with that number.")
        await request.app.state.cache.delete(f"grants:{row['grantee_type']}:{row['grantee_id']}")
        await audit(request, ctx, "success", kind="access", rtype="AccessGrant",
                    reasons=[f"grant {grant_id} revoked ({row['grantee_type']} {row['grantee_id']})", f"reason: {reason}"])
        return respond(_row(row))
