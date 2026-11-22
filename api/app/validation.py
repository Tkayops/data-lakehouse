"""Manual validation layer for patient data (migration 040): see one person across the layers, find the people whose
layers disagree, and record what a data steward decided.

    GET  /api/v1/validation/queue                      people whose layers disagree   ?status=open|reviewed|all
                                                       ?kind=error|conflict|no_source|all  ?limit= ?offset=
    GET  /api/v1/validation/patient/{id}/compare       one person: source rows, curated record and FHIR output side by side
    GET  /api/v1/validation/patient/{id}/reviews       the decisions recorded for them, newest first
    POST /api/v1/validation/patient/{id}/verdict       {"verdict": "verified|discrepancy|needs_fix", "fields": [...], "note": "..."}

Layers compared, for the same person:
  source   the rows the demo EHR and SIMBIS landed in staging, normalised to the curated shape
  core     the curated core.patient the build published
  fhir     what this API returns for the Patient, identified (what a caller with full access sees)
A disagreement on the record the build used (kind "error") is a build or mapping fault; on another source's record
(kind "conflict") it is two systems that disagree about the person, which a steward decides; a person with no source
row at all is kind "no_source". The national ID is compared but never returned, only whether it matches.

Data stewards only. Every call is authorised and audited like opening the record, and gives a reason (X-Access-Reason).
"""
import json
import re

from fastapi import Request

from . import fhir
from .errors import ApiError

FIELDS = ["given_name", "family_name", "birth_date", "sex", "phone", "email", "address_line", "city",
          "home_facility_id", "national_id"]
VERDICTS = ("verified", "discrepancy", "needs_fix")
COMPARTMENT = [n for n, t in fhir.FHIR_TYPES.items() if n != "Patient" and "patient" in t.params]
SHOWN_ISSUES = 12


def clean(v):
    v = None if v is None else str(v).strip()
    return v or None


def fhir_fields(core: dict, res: dict) -> list[dict]:
    """The curated record against the FHIR Patient the API built from it, field by field. Values of the national ID
    are not returned, only the status. A field the caller's level masks shows up as missing_in_fhir."""
    name = (res.get("name") or [{}])[0]
    tele = {t.get("system"): t.get("value") for t in res.get("telecom") or []}
    addr = (res.get("address") or [{}])[0]
    ids = {i.get("system"): i.get("value") for i in res.get("identifier") or []}
    org = ((res.get("managingOrganization") or {}).get("reference") or "").removeprefix("Organization/")
    bd = core.get("birth_date")
    pairs = [
        ("given_name", clean(core.get("given_name")), clean((name.get("given") or [None])[0])),
        ("family_name", clean(core.get("family_name")), clean(name.get("family"))),
        ("birth_date", bd.isoformat() if bd else None, clean(res.get("birthDate"))),
        ("sex", clean(core.get("sex")), clean(res.get("gender"))),
        ("phone", clean(core.get("phone")), clean(tele.get("phone"))),
        ("email", clean(core.get("email")), clean(tele.get("email"))),
        ("address_line", clean(core.get("address_line")), clean((addr.get("line") or [None])[0])),
        ("city", clean(core.get("city")), clean(addr.get("city"))),
        ("home_facility_id", clean(core.get("home_facility_id")), clean(org)),
        ("national_id", clean(core.get("national_id_text")), clean(ids.get("urn:hdw:national-id"))),
    ]
    out = []
    for field, c, f in pairs:
        status = ("match" if c == f else "missing_in_fhir" if f is None else "missing_in_core" if c is None else "differs")
        hidden = field == "national_id"
        out.append({"field": field, "core": None if hidden else c, "fhir": None if hidden else f, "status": status,
                    **({"hidden": True} if hidden else {})})
    return out


def summarise(sources: list[dict], fhir_layer: list[dict], counts: dict) -> dict:
    """One verdict on the comparison: consistent, or the list of what disagrees."""
    issues = []
    if not sources:
        issues.append("No source row is linked to this person: nothing to compare the curated record with.")
    for s in sources:
        if s["differing"]:
            kind = "the record the build used" if s["is_current"] else "another record of this person"
            issues.append(f"{s['system']} {s['source_patient_id']} ({kind}) differs from the curated record on: "
                          f"{', '.join(s['differing'])}.")
    bad = [f["field"] for f in fhir_layer if f["status"] != "match"]
    if bad:
        issues.append(f"The FHIR Patient differs from the curated record on: {', '.join(bad)}.")
    enc = counts.get("encounter") or {}
    landed = sum((enc.get("staging") or {}).values())
    if enc.get("staging") and landed != enc.get("core"):
        issues.append(f"Encounters: {landed} landed in staging but {enc.get('core')} in core.")
    if enc.get("fhir") is not None and enc.get("fhir") != enc.get("core"):
        issues.append(f"Encounters: {enc.get('core')} in core but {enc.get('fhir')} through FHIR.")
    return {"status": "consistent" if not issues else "discrepancies", "issues": issues[:SHOWN_ISSUES],
            "issue_count": len(issues)}


def register(app, *, context, authorize, audit, respond, Denied):
    async def steward_only(request: Request, ctx):
        if "data_steward" not in (ctx.subject.roles if ctx.subject else []):
            reasons = ["patient data validation is for data stewards only"]
            await audit(request, ctx, "denied", kind="fhir", rtype="Validation", reasons=reasons)
            raise Denied(reasons)

    def reason(request: Request) -> str:
        why = re.sub(r"[^\w .,:/#()-]", "", request.headers.get("x-access-reason", ""))[:200].strip()
        if not why:
            raise ApiError(400, "invalid", "Say why you are opening this (header X-Access-Reason): it is recorded.")
        return why

    async def resolve(request: Request, afya_id: str) -> str:
        async with request.app.state.db.pool.acquire() as conn:
            current = await conn.fetchval("SELECT coalesce(merged_into, afya_id) FROM mpi.person WHERE afya_id = $1",
                                          afya_id.strip().upper())
        if current is None:
            raise ApiError(404, "not-found", "No person with that Afya ID.")
        return current

    async def layers(request: Request, ctx, afya_id: str, with_fhir: bool = True) -> dict:
        db = request.app.state.db
        async with db.pool.acquire() as conn:
            raw = await conn.fetchval("SELECT validation.compare_patient($1)", afya_id)
        if raw is None:
            raise ApiError(404, "not-found", "That person has no curated record yet (the build has not published them).")
        out = json.loads(raw) if isinstance(raw, str) else raw
        if not with_fhir:
            return out
        decision = await authorize(request, ctx, kind="fhir", rtype="Patient", domains=["core"], action="read",
                                   patient=afya_id)
        t = fhir.FHIR_TYPES["Patient"]
        async with db.governed(decision.get("row_filter"), ctx.subject) as conn:
            row = await conn.fetchrow(f"SELECT t.* FROM {t.sql({})} t WHERE t.id = $1", afya_id)
        masked = sorted(decision.get("mask_tags") or [])
        res = fhir.map_patient(dict(row), set(masked)) if row else None
        out["fhir"] = {"found": res is not None, "masked": masked,
                       "fields": fhir_fields(dict(row), res) if row else []}
        counts = {}
        for rtype in COMPARTMENT:
            ft = fhir.FHIR_TYPES[rtype]
            try:
                d = await authorize(request, ctx, kind="fhir", rtype=rtype, domains=ft.domains({}), action="search",
                                    patient=afya_id)
            except Denied:
                counts[rtype] = None
                continue
            async with db.governed(d.get("row_filter"), ctx.subject) as conn:
                counts[rtype] = await conn.fetchval(f"SELECT count(*) FROM {ft.sql({})} t WHERE t.patient_id = $1", afya_id)
        out["counts"]["fhir"] = counts
        out["counts"]["encounter"]["fhir"] = counts.get("Encounter")
        out["summary"] = summarise(out["sources"], out["fhir"]["fields"], out["counts"])
        return out

    @app.get("/api/v1/validation/queue", tags=["validation"])
    async def queue(request: Request):
        """People whose layers disagree, errors first, with their latest verdict. open = never reviewed, or the
        curated record has been rewritten since the last review."""
        ctx = await context(request)
        await steward_only(request, ctx)
        why = reason(request)
        q = request.query_params
        status, kind = q.get("status", "open"), q.get("kind", "all")
        if status not in ("open", "reviewed", "all") or kind not in ("error", "conflict", "no_source", "all"):
            raise ApiError(400, "invalid", "status: open, reviewed or all. kind: error, conflict, no_source or all.")
        try:
            limit, offset = max(1, min(int(q.get("limit", 50)), 200)), max(0, int(q.get("offset", 0)))
        except ValueError:
            raise ApiError(400, "invalid", "limit and offset must be numbers.") from None
        decision = await authorize(request, ctx, kind="fhir", rtype="Patient", domains=["core"], action="search")
        base = """WITH d AS MATERIALIZED (SELECT * FROM validation.patient_diffs() WHERE cardinality(differing_fields) > 0),
                  lr AS (SELECT DISTINCT ON (afya_id) afya_id, verdict, reviewed_at, reviewer
                         FROM validation.review ORDER BY afya_id, reviewed_at DESC),
                  qq AS (SELECT d.afya_id, d.source_system, d.source_patient_id, d.differing_fields,
                                CASE WHEN d.source_system IS NULL THEN 'no_source' WHEN d.is_current THEN 'error'
                                     ELSE 'conflict' END AS kind,
                                lr.verdict, lr.reviewed_at, lr.reviewer,
                                (lr.verdict IS NULL OR lr.reviewed_at < d.patient_loaded_at) AS open
                         FROM d LEFT JOIN lr ON lr.afya_id = d.afya_id)"""
        where = {"open": "open", "reviewed": "NOT open", "all": "true"}[status] + ("" if kind == "all" else " AND kind = $1")
        args = [] if kind == "all" else [kind]
        async with request.app.state.db.pool.acquire() as conn:
            rows = await conn.fetch(
                f"{base} SELECT *, count(*) OVER () AS total FROM qq WHERE {where} "
                f"ORDER BY (kind = 'error') DESC, (kind = 'conflict') DESC, afya_id, source_system "
                f"LIMIT {limit} OFFSET {offset}", *args)
            summary = await conn.fetch(f"{base} SELECT kind, open, count(*) AS n FROM qq GROUP BY kind, open")
        items = [{k: v for k, v in dict(r).items() if k != "total"} for r in rows]
        await audit(request, ctx, "success", kind="fhir", rtype="Validation/queue", decision=decision, count=len(items),
                    reasons=[f"validation queue: status={status}, kind={kind}", f"reason: {why}"])
        return respond({"total": rows[0]["total"] if rows else 0, "count": len(items), "items": items,
                        "summary": [{"kind": r["kind"], "open": r["open"], "count": r["n"]} for r in summary]})

    @app.get("/api/v1/validation/patient/{rid}/compare", tags=["validation"])
    async def compare(rid: str, request: Request):
        ctx = await context(request)
        await steward_only(request, ctx)
        why = reason(request)
        afya_id = await resolve(request, rid)
        out = await layers(request, ctx, afya_id)
        async with request.app.state.db.pool.acquire() as conn:
            last = await conn.fetchrow("SELECT verdict, reviewer, reviewed_at, note FROM validation.review "
                                       "WHERE afya_id = $1 ORDER BY reviewed_at DESC LIMIT 1", afya_id)
        out["last_review"] = dict(last) if last else None
        await audit(request, ctx, "success", kind="fhir", rtype="Validation/compare", patient=afya_id,
                    reasons=[f"compared across layers: {out['summary']['status']}", f"reason: {why}"])
        return respond(out)

    @app.get("/api/v1/validation/patient/{rid}/reviews", tags=["validation"])
    async def reviews(rid: str, request: Request):
        ctx = await context(request)
        await steward_only(request, ctx)
        why = reason(request)
        afya_id = await resolve(request, rid)
        await authorize(request, ctx, kind="fhir", rtype="Patient", domains=["core"], action="read", patient=afya_id)
        async with request.app.state.db.pool.acquire() as conn:
            rows = await conn.fetch("SELECT id, verdict, fields, note, auto_diff, reviewer, reason, reviewed_at "
                                    "FROM validation.review WHERE afya_id = $1 ORDER BY reviewed_at DESC LIMIT 50", afya_id)
        await audit(request, ctx, "success", kind="fhir", rtype="Validation/reviews", patient=afya_id, count=len(rows),
                    reasons=[f"reason: {why}"])
        return respond({"afya_id": afya_id, "count": len(rows), "reviews": [dict(r) for r in rows]})

    @app.post("/api/v1/validation/patient/{rid}/verdict", tags=["validation"], status_code=201)
    async def verdict(rid: str, request: Request):
        """Record a decision. It is appended to the log, never edited: decide again to change it."""
        ctx = await context(request)
        await steward_only(request, ctx)
        why = reason(request)
        try:
            body = await request.json()
        except ValueError:
            raise ApiError(400, "invalid", "Send a JSON body.") from None
        if not isinstance(body, dict) or body.get("verdict") not in VERDICTS:
            raise ApiError(400, "invalid", f'Send {{"verdict": one of {", ".join(VERDICTS)}, "fields": [...], "note": "..."}}.')
        flagged = body.get("fields") or []
        if not isinstance(flagged, list) or not set(map(str, flagged)) <= set(FIELDS + ["encounters"]):
            raise ApiError(400, "invalid", f"fields: any of {', '.join(FIELDS + ['encounters'])}.")
        note = str(body.get("note") or "").strip()
        if len(note) > 2000:
            raise ApiError(400, "invalid", "note: at most 2000 characters.")
        if body["verdict"] != "verified" and not flagged and not note:
            raise ApiError(400, "invalid", "A discrepancy needs the fields flagged or a note saying what is wrong.")
        afya_id = await resolve(request, rid)
        await authorize(request, ctx, kind="fhir", rtype="Patient", domains=["core"], action="read", patient=afya_id)
        now_layers = await layers(request, ctx, afya_id, with_fhir=False)
        auto = sorted({f for s in now_layers["sources"] for f in s["differing"]})
        who = ctx.subject.username or ctx.subject.id
        async with request.app.state.db.pool.acquire() as conn:
            row = await conn.fetchrow(
                "INSERT INTO validation.review (afya_id, verdict, fields, note, auto_diff, reviewer, reason) "
                "VALUES ($1, $2, $3, $4, $5, $6, $7) RETURNING id, afya_id, verdict, fields, note, auto_diff, reviewer, reason, reviewed_at",
                afya_id, body["verdict"], sorted(set(map(str, flagged))), note, auto, who, why)
        await audit(request, ctx, "success", kind="fhir", rtype="Validation/verdict", patient=afya_id,
                    reasons=[f"validation verdict: {body['verdict']}" + (f" ({', '.join(flagged)})" if flagged else ""),
                             f"reason: {why}"])
        return respond(dict(row), 201)
