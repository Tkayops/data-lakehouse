"""Afya ID (migration 029): find a person by any identifier, pull their whole record, and the research view.

    POST /fhir/Patient/_search              identifier=<system>|<value> (a POST, so the identifier is in no URL or log)
    GET  /fhir/Patient/{afya-id}/$everything  every part of the record the caller may see, across all facilities
    GET  /api/v1/afya/{afya-id}/timeline     the same, as one dated list
    header X-View: research                  data stewards only: the record exactly as research sees it

Registered on the app by main.py (register()), which passes in its shared request handling.
"""
import json
import pathlib
import re
from dataclasses import replace
from urllib.parse import parse_qs, urlsplit

from fastapi import Request
from fastapi.responses import FileResponse, JSONResponse

from . import fhir
from .auth import Subject
from .config import settings
from .errors import ApiError

STATIC = pathlib.Path(__file__).parent / "static"
VIEWER_FILES = {"viewer.js": STATIC / "viewer/viewer.js", "viewer.css": STATIC / "viewer/viewer.css",
                "vendor/keycloak.js": STATIC / "vendor/keycloak-js-26.2.5/keycloak.js",
                "vendor/deprecations.js": STATIC / "vendor/keycloak-js-26.2.5/deprecations.js"}

FHIR_JSON = "application/fhir+json"
COMPARTMENT = [n for n, t in fhir.FHIR_TYPES.items() if n != "Patient" and "patient" in t.params]
MAX_PAGE = 1000
# Where each resource type keeps the date the timeline sorts by (first one present wins).
DATE_PATHS = [("period", "start"), ("effectiveDateTime",), ("recordedDate",), ("authoredOn",), ("issued",),
              ("performedPeriod", "start"), ("whenHandedOver",), ("created",), ("occurrenceDateTime",), ("date",)]


def _date(res: dict) -> str | None:
    for path in DATE_PATHS:
        v = res
        for k in path:
            v = v.get(k) if isinstance(v, dict) else None
        if isinstance(v, str):
            return v
    return None


def _summary(res: dict) -> str:
    if res.get("resourceType") == "Encounter":
        # A visit reads as "Cardiology · finished · Ward 3", not just its status.
        what = (res.get("serviceType") or {}).get("text") or (res.get("class") or {}).get("display") or "Encounter"
        where = (((res.get("location") or [{}])[0]).get("location") or {}).get("display")
        return " \u00b7 ".join(x for x in (what, res.get("status"), where) if x)
    for k in ("code", "type", "medicationCodeableConcept", "class"):
        v = res.get(k)
        if isinstance(v, list):
            v = v[0] if v else None
        if isinstance(v, dict):
            if v.get("text"):
                return v["text"]
            c = (v.get("coding") or [{}])[0]
            if c.get("display") or c.get("code"):
                return c.get("display") or c.get("code")
    return res.get("status", "")


def register(app, *, context, authorize, audit, respond, Denied, encode_cursor, decode_cursor, next_url):
    async def identifier_system(conn, given: str) -> str | None:
        row = await conn.fetchrow("SELECT code FROM mpi.system WHERE code = $1 OR uri = $1", given)
        if row:
            return row["code"]
        for prefix in ("insurer/", fhir.AFYA_ID_SYSTEM.rsplit("/", 1)[0] + "/insurer/"):
            if given.startswith(prefix) and re.fullmatch(r"ORG-[A-Z0-9-]+", given[len(prefix):]):
                return "insurer/" + given[len(prefix):]
        return None

    async def resolve(request: Request, afya_id: str) -> str:
        """The current Afya ID (a merged one points at its survivor); 404 when there is none."""
        async with request.app.state.db.pool.acquire() as conn:
            current = await conn.fetchval("SELECT coalesce(merged_into, afya_id) FROM mpi.person WHERE afya_id = $1",
                                          afya_id.strip().upper())
        if current is None:
            raise ApiError(404, "not-found", "No person with that Afya ID.")
        return current

    def reason(request: Request, ctx) -> str:
        """Data stewards say why they open a record (X-Access-Reason); it goes into the audit trail."""
        why = re.sub(r"[^\w .,:/#()-]", "", request.headers.get("x-access-reason", ""))[:200].strip()
        if "data_steward" in (ctx.subject.roles if ctx.subject else []) and not why:
            raise ApiError(400, "invalid", "Data stewards give a reason for opening a record (header X-Access-Reason).")
        return why

    async def research_view(request: Request, ctx, afya_id: str):
        """X-View: research. Only a data steward; their own access to the record is checked (and alerted) first,
        then every read is decided as the research role would be, so the view is exactly what research gets."""
        if "data_steward" not in (ctx.subject.roles if ctx.subject else []):
            raise Denied(["the research view is for data stewards only"])
        await authorize(request, ctx, kind="fhir", rtype="Patient", domains=["core"], action="read", patient=afya_id)
        research = Subject(id=ctx.subject.id, username=ctx.subject.username, roles=["data_scientist"],
                           scopes=["user/*.rs", "hdw/*.read"], facility_ids=[], clearance="N", sensitivity=[], org_id=None)
        return replace(ctx, subject=research, purpose="HRESCH", use_grants=False)

    async def everything(request: Request, ctx, afya_id: str, types: list[str], since: str | None,
                         start: int, after: str | None, limit: int):
        """Reads each part of the record under its own decision. Returns (resources, refused types, next position)."""
        out, refused = [], []
        for i, rtype in enumerate(types):
            if i < start:
                continue
            t = fhir.FHIR_TYPES[rtype]
            try:
                decision = await authorize(request, ctx, kind="fhir", rtype=rtype, domains=t.domains({}), action="search",
                                           patient=afya_id)
            except Denied:
                refused.append(rtype)
                continue
            mask = set(decision.get("mask_tags") or [])
            src = t.sql({})
            where, args = (["t.id = $1"] if rtype == "Patient" else ["t.patient_id = $1"]), [afya_id]
            if since and t.date_param:
                args.append(since)
                where.append(f"t.{t.date_param[1]} >= (${len(args)}::text)::timestamptz")
            if after and i == start:
                args.append(after)
                where.append(f"t.id > ${len(args)}")
            room = limit - len(out)
            sql = (f"SELECT t.* FROM {src} t" if rtype == "Patient"
                   else f"SELECT t.*, p.research_id FROM {src} t LEFT JOIN core.patient p ON p.patient_id = t.patient_id") \
                + f" WHERE {' AND '.join(where)} ORDER BY t.id LIMIT {room + 1}"
            async with request.app.state.db.governed(decision.get("row_filter"), ctx.subject) as conn:
                rows = await conn.fetch(sql, *args)
            out += [(rtype, t.mapper(dict(r), mask)) for r in rows[:room]]
            if len(rows) > room:
                return out, refused, (i, rows[room - 1]["id"])
        return out, refused, None

    def parse(request: Request) -> tuple[list[str], str | None, int]:
        q = request.query_params
        types = ["Patient"] + COMPARTMENT
        if q.get("_type"):
            wanted = [x.strip() for x in q["_type"].split(",") if x.strip()]
            unknown = [x for x in wanted if x not in types]
            if unknown:
                raise ApiError(400, "invalid", f"_type: not part of a patient's record: {', '.join(unknown)}.")
            types = [x for x in types if x in wanted]
        try:
            limit = max(1, min(int(q.get("_count", 500)), MAX_PAGE))
        except ValueError:
            raise ApiError(400, "invalid", "_count must be a number.") from None
        return types, q.get("_since"), limit

    @app.post("/fhir/Patient/_search", tags=["fhir"])
    async def patient_identifier_search(request: Request):
        """Find a person by an identifier. The value is hashed inside the warehouse (the API's session holds the key)
        and never logged; the audit trail records only which kind of identifier was used and whether it matched.
        A person the caller may not see is answered exactly as one who does not exist."""
        ctx = await context(request)
        form = parse_qs((await request.body()).decode("utf-8", "replace"), max_num_fields=10)
        ident = (form.get("identifier") or [""])[0]
        if "|" not in ident or not ident.split("|", 1)[1].strip():
            raise ApiError(400, "invalid", "Send identifier=<system>|<value>, for example national-id|12345678.")
        given, value = ident.split("|", 1)
        db = request.app.state.db
        async with db.pool.acquire() as conn:
            system = await identifier_system(conn, given.strip())
        if system is None:
            raise ApiError(400, "invalid", f"Unknown identifier system {given.strip()!r}.")
        await authorize(request, ctx, kind="fhir", rtype="Patient", domains=["core"], action="lookup",
                        extra={"identifier_system": system})
        async with db.pool.acquire() as conn:
            if system == "afya":
                afya_id = await conn.fetchval("SELECT coalesce(merged_into, afya_id) FROM mpi.person WHERE afya_id = $1",
                                              value.strip().upper())
            else:
                afya_id = await conn.fetchval("SELECT mpi.find($1, $2)", system, value)
        entries = []
        if afya_id:
            t = fhir.FHIR_TYPES["Patient"]
            try:
                decision = await authorize(request, ctx, kind="fhir", rtype="Patient", domains=["core"], action="read",
                                           patient=afya_id)
                async with db.governed(decision.get("row_filter"), ctx.subject) as conn:
                    row = await conn.fetchrow(f"SELECT t.* FROM {t.sql({})} t WHERE t.id = $1", afya_id)
                if row:
                    res = fhir.map_patient(dict(row), set(decision.get("mask_tags") or []))
                    entries.append({"fullUrl": f"{request.base_url}fhir/Patient/{res['id']}", "resource": res,
                                    "search": {"mode": "match"}})
            except Denied:
                pass  # recorded by authorize; the caller sees "not found"
        await audit(request, ctx, "success", kind="fhir-lookup", rtype="Patient",
                    patient=afya_id if entries else None, count=len(entries),
                    reasons=[f"identifier lookup by {system}: {'found' if entries else 'not found'}"])
        return respond({"resourceType": "Bundle", "type": "searchset", "total": len(entries), "entry": entries},
                       media_type=FHIR_JSON)

    @app.get("/fhir/Patient/{rid}/$everything", tags=["fhir"])
    async def patient_everything(rid: str, request: Request):
        ctx = await context(request)
        afya_id = await resolve(request, rid)
        why = reason(request, ctx)
        view = request.headers.get("x-view", "").lower()
        reader = await research_view(request, ctx, afya_id) if view == "research" else ctx
        types, since, limit = parse(request)
        start, after = (0, None)
        if request.query_params.get("_page"):
            start, after = decode_cursor(request, request.query_params["_page"])
        resources, refused, nxt = await everything(request, reader, afya_id, types, since, start, after, limit)
        links = [{"relation": "self", "url": str(request.url)}]
        if nxt:
            links.append({"relation": "next", "url": str(request.base_url)[:-1] + next_url(request, encode_cursor(request, list(nxt)), "_page")})
        await audit(request, ctx, "success", kind="fhir", rtype="Patient/$everything", patient=afya_id, count=len(resources),
                    reasons=[f"view={view or 'own'}"] + ([f"reason: {why}"] if why else [])
                    + ([f"refused: {', '.join(refused)}"] if refused else []))
        entries = [{"fullUrl": f"{request.base_url}fhir/{rtype}/{res['id']}", "resource": res, "search": {"mode": "match"}}
                   for rtype, res in resources]
        return respond({"resourceType": "Bundle", "type": "searchset", "total": len(entries), "link": links, "entry": entries},
                       media_type=FHIR_JSON)

    @app.get("/api/v1/afya/{rid}/timeline", tags=["afya"])
    async def afya_timeline(rid: str, request: Request):
        """The record as one dated list, newest first, built from the same checked reads as $everything."""
        ctx = await context(request)
        afya_id = await resolve(request, rid)
        why = reason(request, ctx)
        view = request.headers.get("x-view", "").lower()
        reader = await research_view(request, ctx, afya_id) if view == "research" else ctx
        types, since, limit = parse(request)
        resources, refused, nxt = await everything(request, reader, afya_id, types, since, 0, None, limit)
        person = next((res for rtype, res in resources if rtype == "Patient"), None)
        events = sorted(({"date": _date(res), "kind": rtype, "id": res["id"], "summary": _summary(res),
                          "status": res.get("status")} for rtype, res in resources if rtype != "Patient"),
                        key=lambda e: e["date"] or "", reverse=True)
        await audit(request, ctx, "success", kind="fhir", rtype="Afya/timeline", patient=afya_id, count=len(events),
                    reasons=[f"view={view or 'own'}"] + ([f"reason: {why}"] if why else [])
                    + ([f"refused: {', '.join(refused)}"] if refused else []))
        return respond({"afya_id": afya_id if view != "research" else None, "view": view or "own", "patient": person,
                        "count": len(events), "truncated": nxt is not None, "refused": refused, "events": events})

    # The review queue: records the matching was unsure of (mpi.review_item), for data stewards to decide.
    def cands(value) -> list[dict]:
        """mpi.review_item.candidates is jsonb, which the pool returns as text."""
        return json.loads(value) if isinstance(value, str) else (value or [])

    def steward_only(ctx):
        if "data_steward" not in (ctx.subject.roles if ctx.subject else []):
            raise Denied(["the review queue is for data stewards only"])

    @app.get("/api/v1/afya/review", tags=["afya"])
    async def review_queue(request: Request):
        """Open review items: the provisional person and each candidate, as identified FHIR Patients, with the score
        and how many visits each has, so a steward can decide whether they are one person."""
        ctx = await context(request)
        steward_only(ctx)
        decision = await authorize(request, ctx, kind="fhir", rtype="Patient", domains=["core"], action="search")
        mask = set(decision.get("mask_tags") or [])
        db = request.app.state.db
        async with db.pool.acquire() as conn:
            items = await conn.fetch("SELECT id, created_at, reason, afya_id, candidates FROM mpi.review_item "
                                     "WHERE status = 'open' ORDER BY created_at LIMIT 50")
        items = [{**dict(i), "candidates": cands(i["candidates"])} for i in items]
        ids = sorted({i["afya_id"] for i in items} | {c["afya_id"] for i in items for c in i["candidates"]})
        people = {}
        if ids:
            t = fhir.FHIR_TYPES["Patient"]
            async with db.governed(decision.get("row_filter"), ctx.subject) as conn:
                rows = await conn.fetch(f"SELECT t.*, (SELECT count(*) FROM core.encounter e WHERE e.patient_id = t.id) AS visits "
                                        f"FROM {t.sql({})} t WHERE t.id = ANY($1::text[])", ids)
            people = {r["id"]: {**fhir.map_patient(dict(r), mask), "visits": r["visits"]} for r in rows}
        out = [{"id": i["id"], "created_at": i["created_at"], "reason": i["reason"], "provisional": people.get(i["afya_id"]),
                "candidates": [{"afya_id": c["afya_id"], "score": c["score"], "patient": people.get(c["afya_id"])}
                               for c in i["candidates"]]} for i in items]
        await audit(request, ctx, "success", kind="fhir", rtype="Afya/review-queue", count=len(out),
                    reasons=[f"open review items listed: {len(out)}"])
        return respond({"count": len(out), "items": out})

    @app.post("/api/v1/afya/review/{item}", tags=["afya"])
    async def review_decide(item: int, request: Request):
        """A steward's decision: {"decision": "same", "afya_id": "<candidate>"} merges the provisional Afya ID into the
        candidate (its records follow at the next build); {"decision": "different"} keeps it separate."""
        ctx = await context(request)
        steward_only(ctx)
        why = reason(request, ctx)
        body = await request.json()
        same = body.get("decision") == "same"
        if body.get("decision") not in ("same", "different") or (same and not body.get("afya_id")):
            raise ApiError(400, "invalid", 'Send {"decision": "same", "afya_id": "<candidate>"} or {"decision": "different"}.')
        db = request.app.state.db
        async with db.pool.acquire() as conn:
            row = await conn.fetchrow("SELECT afya_id, candidates FROM mpi.review_item WHERE id = $1 AND status = 'open'", item)
            if row is None:
                raise ApiError(404, "not-found", "No open review item with that number.")
            if same and body["afya_id"] not in {c["afya_id"] for c in cands(row["candidates"])}:
                raise ApiError(400, "invalid", "That Afya ID is not one of this item's candidates.")
            for person in [row["afya_id"]] + ([body["afya_id"]] if same else []):
                await authorize(request, ctx, kind="fhir", rtype="Patient", domains=["core"], action="read", patient=person)
            who = f"{ctx.subject.username or ctx.subject.id}: {why}"[:200]
            await conn.execute("SELECT mpi.decide($1, $2, $3)", item, body["afya_id"] if same else None, who)
        await audit(request, ctx, "success", kind="fhir", rtype="Afya/review-decision", patient=row["afya_id"],
                    reasons=[f"review item {item}: {'same person as ' + body['afya_id'] if same else 'a different person'}",
                             f"reason: {why}"])
        return respond({"item": item, "decision": body["decision"], "afya_id": body.get("afya_id") if same else row["afya_id"]})

    # The records viewer (a page for data stewards): served by the API so it needs no other origin. Scripts come only
    # from here (keycloak-js is vendored), and the page cannot be framed.
    def csp() -> dict:
        kc = urlsplit(settings().oidc_issuer or "http://localhost:8080/realms/hdw")
        origin = f"{kc.scheme}://{kc.netloc}"
        return {"Content-Security-Policy": f"default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; "
                                           f"connect-src 'self' {origin}; frame-src {origin}; frame-ancestors 'none'; "
                                           f"base-uri 'none'; form-action 'self' {origin}",
                "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer", "Cache-Control": "no-store"}

    @app.get("/viewer", include_in_schema=False)
    @app.get("/viewer/", include_in_schema=False)
    async def viewer_page():
        return FileResponse(STATIC / "viewer/index.html", media_type="text/html", headers=csp())

    @app.get("/viewer/config.json", include_in_schema=False)
    async def viewer_config():
        issuer = settings().oidc_issuer or "http://localhost:8080/realms/hdw"
        return JSONResponse({"keycloak_url": issuer.rsplit("/realms/", 1)[0], "realm": issuer.rsplit("/realms/", 1)[1],
                             "client_id": "records-viewer"}, headers=csp())

    @app.get("/viewer/{name:path}", include_in_schema=False)
    async def viewer_file(name: str):
        path = VIEWER_FILES.get(name)
        if path is None:
            raise ApiError(404, "not-found", "No such file.")
        kind = "text/javascript" if name.endswith(".js") else "text/css"
        return FileResponse(path, media_type=kind, headers=csp())
