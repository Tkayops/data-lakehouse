"""Health Data Warehouse Data API.

Every data request follows the same path:
  authenticate -> OPA decision (fail closed) -> query under row-level security -> apply masks -> AuditEvent (fail closed) -> respond.
"""
import asyncio
import base64
import hashlib
import json
import os
import time
import uuid
from datetime import datetime, timezone
from contextlib import asynccontextmanager
from dataclasses import dataclass
from urllib.parse import urlencode

import httpx
import redis.asyncio as redis
from cryptography.fernet import Fernet, InvalidToken
from fastapi import FastAPI, Request
from fastapi.encoders import jsonable_encoder
from fastapi.responses import FileResponse, JSONResponse, Response

from . import access, afya, bulk, fhir, validation
from .audit import AuditLog
from .auth import Authenticator, Subject
from .config import settings
from .db import Database, Dataset, quote_ident
from .errors import ApiError
from .masking import filter_allowed, select_expressions
from .metrics import LATENCY, REQUESTS, render
from .policy import Policy
from .prediction import ReadmissionModel

FHIR_JSON = "application/fhir+json"
RESERVED = {"columns", "limit", "after"}
OPS = {"gte": ">=", "lte": "<=", "gt": ">", "lt": "<"}


@dataclass
class Ctx:
    subject: Subject | None
    purpose: str | None
    request_id: str
    client_ip: str | None
    method: str
    path: str
    use_grants: bool = True   # False for the steward's research view, which must show exactly what research sees


class Denied(ApiError):
    def __init__(self, reasons: list[str]):
        super().__init__(403, "forbidden", "Access denied by policy.")
        self.reasons = reasons


@asynccontextmanager
async def lifespan(app: FastAPI):
    s = settings()
    app.state.db = Database(s)
    app.state.policy = Policy(s)
    app.state.audit = AuditLog(s)
    app.state.cache = redis.from_url(s.valkey_url, decode_responses=True)
    app.state.auth = Authenticator(s)
    app.state.model = ReadmissionModel(s)
    secret = (s.dev_jwt_secret or "") + ":cursor"
    app.state.cursor = Fernet(base64.urlsafe_b64encode(hashlib.sha256(secret.encode()).digest()))
    for attempt in range(30):  # dependencies may still be starting
        try:
            await app.state.db.start()
            await app.state.audit.start()
            break
        except Exception:
            if attempt == 29:
                raise
            await asyncio.sleep(2)
    yield
    await app.state.audit.close()
    await app.state.policy.close()
    await app.state.db.close()
    await app.state.cache.aclose()


app = FastAPI(title="Health Data Warehouse API", version="0.1.0", lifespan=lifespan,
              description="FHIR R4 facade and governed dataset access. Every call is policy-checked and audited.")


@app.middleware("http")
async def measure(request: Request, call_next):
    started, status = time.perf_counter(), 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        route = request.scope.get("route")
        path = getattr(route, "path", "unmatched")  # the route template keeps label cardinality low
        if path not in ("/metrics", "/health"):
            REQUESTS.labels(path, request.method, str(status)).inc()
            LATENCY.labels(path).observe(time.perf_counter() - started)


@app.get("/metrics", include_in_schema=False)
async def metrics():
    body, content_type = render()
    return Response(body, media_type=content_type)


# Shared request handling -------------------------------------------------------------------------
async def context(request: Request) -> Ctx:
    fwd = request.headers.get("x-forwarded-for")
    ctx = Ctx(None, request.headers.get("x-purpose-of-use"), request.headers.get("x-request-id") or str(uuid.uuid4()),
              fwd.split(",")[0].strip() if fwd else (request.client.host if request.client else None),
              request.method, request.url.path)
    request.state.ctx = ctx
    ctx.subject = await request.app.state.auth.subject(request)
    return ctx


async def audit(request: Request, ctx: Ctx, outcome: str, *, kind=None, rtype=None, decision=None, patient=None,
                count=None, reasons=None):
    s = ctx.subject
    await request.app.state.audit.record(
        action="R" if ctx.method == "GET" and count in (0, 1) and patient else "E",
        outcome=outcome, subject_id=s.id if s else None, subject_roles=s.roles if s else None,
        org_id=s.org_id if s else None, purpose=ctx.purpose, client_ip=ctx.client_ip, method=ctx.method, path=ctx.path,
        resource_kind=kind, resource_type=rtype, patient_id=patient, record_count=count,
        access_level=(decision or {}).get("level"), alerts=(decision or {}).get("alerts") or None,
        reasons=reasons or (decision or {}).get("reasons"), request_id=ctx.request_id)


async def authorize(request: Request, ctx: Ctx, *, kind: str, rtype: str, domains: list[str], action: str,
                    patient: str | None = None, labels: dict | None = None, extra: dict | None = None) -> dict:
    resource = {"kind": kind, "type": rtype, "domains": domains, **(extra or {})}
    inp = {"subject": ctx.subject.for_policy(), "action": action, "purpose": ctx.purpose, "resource": resource}
    # Access grants (app/access.py): the grants that cover this endpoint go to OPA beside the token's roles.
    grants = await access.load_grants(request, ctx.subject, settings().grant_cache_ttl_s) if ctx.use_grants else []
    inp["subject"], grant_cfg, _ = access.apply_grants(inp["subject"], grants, kind, rtype, domains)
    if grant_cfg:
        inp["grants"] = grant_cfg
    if patient:
        resource["patient"] = patient
        inp["consents"] = await request.app.state.db.consents(patient, request.app.state.cache)
    if labels:
        resource["labels"] = labels
    decision = await request.app.state.policy.decide(inp)
    if not decision.get("allow"):
        await audit(request, ctx, "denied", kind=kind, rtype=rtype, decision=decision, patient=patient)
        raise Denied(decision.get("reasons") or [])
    return decision


def respond(content, status=200, media_type="application/json"):
    return JSONResponse(jsonable_encoder(content), status_code=status, media_type=media_type)


@app.exception_handler(ApiError)
async def api_error(request: Request, exc: ApiError):
    reasons = getattr(exc, "reasons", None)
    ctx = getattr(request.state, "ctx", None)
    if exc.status == 401 and ctx is not None:  # record failed sign-ins too; a failure here must not hide the 401
        try:
            await audit(request, ctx, "denied", reasons=[exc.message])
        except ApiError:
            pass
    if request.url.path.startswith("/fhir"):
        code = {401: "login", 403: "forbidden", 404: "not-found", 400: "invalid"}.get(exc.status, "exception")
        issues = [{"severity": "error", "code": code, "diagnostics": exc.message}]
        issues += [{"severity": "information", "code": "informational", "diagnostics": r} for r in reasons or []]
        return respond({"resourceType": "OperationOutcome", "issue": issues}, exc.status, FHIR_JSON)
    body = {"error": exc.code, "message": exc.message}
    if reasons:
        body["reasons"] = reasons
    return respond(body, exc.status)


def encode_cursor(request: Request, values: list) -> str:
    return request.app.state.cursor.encrypt(json.dumps(jsonable_encoder(values)).encode()).decode()


def decode_cursor(request: Request, token: str) -> list:
    try:
        return json.loads(request.app.state.cursor.decrypt(token.encode()))
    except (InvalidToken, ValueError):
        raise ApiError(400, "invalid-cursor", "The paging cursor is not valid.") from None


def next_url(request: Request, cursor: str, key: str) -> str:
    params = [(k, v) for k, v in request.query_params.multi_items() if k != key] + [(key, cursor)]
    return f"{request.url.path}?{urlencode(params)}"


# Health and metadata -----------------------------------------------------------------------------
@app.get("/health", tags=["meta"])
async def health(request: Request):
    db_ok = await request.app.state.db.ping()
    try:
        await request.app.state.policy.decide({}, count=False)
        opa_ok = True
    except ApiError:
        opa_ok = False
    ok = db_ok and opa_ok
    return respond({"status": "ok" if ok else "degraded", "database": db_ok, "policy": opa_ok}, 200 if ok else 503)


@app.get("/fhir/metadata", tags=["fhir"])
async def metadata(request: Request):
    return respond(fhir.capability_statement(str(request.base_url) + "fhir"), media_type=FHIR_JSON)


# Afya ID: identifier search, the whole record, the timeline, the research view (app/afya.py) ------------
afya.register(app, context=context, authorize=authorize, audit=audit, respond=respond, Denied=Denied,
              encode_cursor=encode_cursor, decode_cursor=decode_cursor, next_url=next_url)


# Access grants and patient data validation (app/access.py, app/validation.py; migration 040) -----------------
access.register(app, context=context, audit=audit, respond=respond, Denied=Denied,
                grant_ttl=settings().grant_cache_ttl_s)
validation.register(app, context=context, authorize=authorize, audit=audit, respond=respond, Denied=Denied)


# FHIR Bulk Data export -----------------------------------------------------------------------------
# Registered before /fhir/{rtype} and /fhir/{rtype}/{rid}, which would otherwise match these paths.
NDJSON = "application/fhir+ndjson"
EXPORT_UNSUPPORTED = ("_since", "_typeFilter", "_elements", "patient", "includeAssociatedData")


def _export_types(level: str, q) -> list[str]:
    compartment = [n for n, t in fhir.FHIR_TYPES.items() if n == "Patient" or "patient" in t.params]
    allowed = compartment if level == "patient" else list(fhir.FHIR_TYPES)
    if "_type" not in q:
        return allowed
    wanted = [x.strip() for x in q["_type"].split(",") if x.strip()]
    unknown = [x for x in wanted if x not in allowed]
    if unknown:
        raise ApiError(400, "invalid", f"_type: not exportable at this level: {', '.join(unknown)}.")
    return list(dict.fromkeys(wanted))


@app.get("/fhir/$export", tags=["fhir"])
async def bulk_export_system(request: Request):
    return await _bulk_kickoff(request, "system")


@app.get("/fhir/Patient/$export", tags=["fhir"])
async def bulk_export_patients(request: Request):
    return await _bulk_kickoff(request, "patient")


async def _bulk_kickoff(request: Request, level: str):
    """Starts an export (FHIR Bulk Data, async pattern). Each type is authorized like a search, with action export:
    the policy allows only roles marked for export, never under break-glass. Rows are read under the same row-level
    security, consent and masks as a search. Types the subject may not export are reported in the manifest."""
    ctx = await context(request)
    s, cache = settings(), request.app.state.cache
    if request.headers.get("prefer", "").replace(" ", "").lower() != "respond-async":
        raise ApiError(400, "invalid", "Bulk export runs asynchronously: send the header Prefer: respond-async.")
    q = request.query_params
    bad = [p for p in EXPORT_UNSUPPORTED if p in q]
    if bad:
        raise ApiError(400, "not-supported", f"Not supported by this server: {', '.join(bad)}.")
    if q.get("_outputFormat", NDJSON) not in (NDJSON, "application/ndjson", "ndjson"):
        raise ApiError(400, "invalid", "_outputFormat must be application/fhir+ndjson.")
    types = _export_types(level, q)
    decisions, refused = {}, {}
    for rtype in types:
        try:
            decisions[rtype] = await authorize(request, ctx, kind="fhir", rtype=rtype,
                                               domains=fhir.FHIR_TYPES[rtype].domains({}), action="export")
        except Denied as e:
            refused[rtype] = e.reasons
    if not decisions:
        raise Denied(sorted({r for rs in refused.values() for r in rs}))
    owner = ctx.subject.id
    job_id = bulk.new_id()
    if not await cache.set(bulk.ACTIVE_KEY.format(owner), job_id, nx=True, ex=s.export_ttl_h * 3600):
        raise ApiError(429, "too-many", "You already have an export running: wait for it, or cancel it.")
    bulk.sweep(s.export_dir, s.export_ttl_h * 3600)
    os.makedirs(bulk.job_dir(s.export_dir, job_id), exist_ok=True)
    job = {"id": job_id, "owner": owner, "status": "in-progress", "request": str(request.url), "level": level,
           "transactionTime": bulk.now_iso(), "types": list(decisions), "output": [], "error": []}
    if refused:
        with open(os.path.join(bulk.job_dir(s.export_dir, job_id), "OperationOutcome.ndjson"), "w") as f:
            f.writelines(bulk.outcome_line(t, r) + "\n" for t, r in refused.items())
        job["error"] = [{"type": "OperationOutcome", "file": "OperationOutcome.ndjson", "count": len(refused)}]
    await bulk.save(cache, job, s.export_ttl_h * 3600)
    asyncio.create_task(_bulk_run(request.app, ctx, job, decisions))
    await audit(request, ctx, "success", kind="fhir-export", rtype="$export", count=len(decisions),
                reasons=[f"export started: {', '.join(decisions)}"] + ([f"refused: {', '.join(refused)}"] if refused else []))
    return Response(status_code=202, headers={"Content-Location": f"{request.base_url}fhir/$export-status/{job_id}"})


async def _bulk_run(app_, ctx: Ctx, job: dict, decisions: dict):
    s, cache, db = settings(), app_.state.cache, app_.state.db
    ttl, total = s.export_ttl_h * 3600, 0
    folder = bulk.job_dir(s.export_dir, job["id"])
    try:
        for rtype, decision in decisions.items():
            t = fhir.FHIR_TYPES[rtype]
            mask = set(decision.get("mask_tags") or [])
            src = t.sql({})
            sql = (f"SELECT t.* FROM {src} t" if rtype == "Patient"
                   else f"SELECT t.*, p.research_id FROM {src} t LEFT JOIN core.patient p ON p.patient_id = t.patient_id") \
                + f" WHERE t.id > $1 ORDER BY t.id LIMIT {s.export_page_size}"
            name, count, last = f"{rtype}.ndjson", 0, ""
            with open(os.path.join(folder, name), "w") as f:
                while True:
                    if (await bulk.load(cache, job["id"]) or {}).get("status") == "cancelled":
                        return
                    async with db.governed(decision.get("row_filter"), ctx.subject) as conn:
                        rows = await conn.fetch(sql, last)
                    for r in rows:
                        f.write(json.dumps(jsonable_encoder(t.mapper(dict(r), mask)), separators=(",", ":")) + "\n")
                    count += len(rows)
                    total += len(rows)
                    if total > s.export_max_resources:
                        raise RuntimeError(f"more than {s.export_max_resources} resources: narrow it with _type")
                    if len(rows) < s.export_page_size:
                        break
                    last = rows[-1]["id"]
            job["output"].append({"type": rtype, "file": name, "count": count})
            await audit_background(app_, ctx, "success", rtype, decision, count)
            current = await bulk.load(cache, job["id"]) or {}
            if current.get("status") == "cancelled":
                return
            await bulk.save(cache, job, ttl)
        job["status"] = "completed"
    except Exception as e:  # recorded in the job; the subject sees it when polling
        job["status"], job["message"] = "failed", str(e)[:300]
    finally:
        if job["status"] != "in-progress":
            current = await bulk.load(cache, job["id"]) or {}
            if current.get("status") != "cancelled":
                await bulk.save(cache, job, ttl)
        await cache.delete(bulk.ACTIVE_KEY.format(job["owner"]))


async def audit_background(app_, ctx: Ctx, outcome: str, rtype: str, decision: dict, count: int):
    s = ctx.subject
    await app_.state.audit.record(
        action="E", outcome=outcome, subject_id=s.id, subject_roles=s.roles, org_id=s.org_id, purpose=ctx.purpose,
        client_ip=ctx.client_ip, method=ctx.method, path=ctx.path, resource_kind="fhir-export", resource_type=rtype,
        patient_id=None, record_count=count, access_level=decision.get("level"), alerts=decision.get("alerts") or None,
        reasons=decision.get("reasons"), request_id=ctx.request_id)


async def _own_job(request: Request, job_id: str) -> tuple[Ctx, dict]:
    ctx = await context(request)
    job = await bulk.load(request.app.state.cache, job_id)
    if job is None or job["owner"] != ctx.subject.id:  # someone else's job looks like no job
        raise ApiError(404, "not-found", "No such export, or it has expired.")
    return ctx, job


@app.get("/fhir/$export-status/{job_id}", tags=["fhir"])
async def bulk_export_status(job_id: str, request: Request):
    ctx, job = await _own_job(request, job_id)
    if job["status"] == "in-progress":
        return Response(status_code=202, headers={"X-Progress": f"{len(job['output'])} of {len(job['types'])} types done",
                                                  "Retry-After": "5"})
    if job["status"] == "cancelled":
        raise ApiError(404, "not-found", "This export was cancelled.")
    if job["status"] == "failed":
        raise ApiError(500, "exception", f"The export failed: {job.get('message', 'unknown error')}")
    base = f"{request.base_url}fhir/$export-file/{job_id}/"
    return respond({"transactionTime": job["transactionTime"], "request": job["request"], "requiresAccessToken": True,
                    "output": [{"type": o["type"], "url": base + o["file"], "count": o["count"]} for o in job["output"]],
                    "error": [{"type": e["type"], "url": base + e["file"]} for e in job["error"]]})


@app.delete("/fhir/$export-status/{job_id}", tags=["fhir"])
async def bulk_export_cancel(job_id: str, request: Request):
    ctx, job = await _own_job(request, job_id)
    s = settings()
    job["status"] = "cancelled"
    await bulk.save(request.app.state.cache, job, s.export_ttl_h * 3600)
    bulk.remove_files(s.export_dir, job_id)
    await audit(request, ctx, "success", kind="fhir-export", rtype="$export", reasons=["export cancelled and its files deleted"])
    return Response(status_code=202)


@app.get("/fhir/$export-file/{job_id}/{name}", tags=["fhir"])
async def bulk_export_file(job_id: str, name: str, request: Request):
    ctx, job = await _own_job(request, job_id)
    files = {o["file"]: o for o in job["output"] + job["error"]}
    if job["status"] != "completed" or name not in files:
        raise ApiError(404, "not-found", "No such file in this export.")
    path = os.path.join(bulk.job_dir(settings().export_dir, job_id), name)
    if not os.path.exists(path):
        raise ApiError(404, "not-found", "The file has expired.")
    await audit(request, ctx, "success", kind="fhir-export", rtype=files[name]["type"], count=files[name].get("count"),
                reasons=[f"export file downloaded: {name}"])
    return FileResponse(path, media_type=NDJSON)


# FHIR --------------------------------------------------------------------------------------------
def _strip_ref(value: str, prefix: str) -> str:
    return value.split("/", 1)[1] if value.startswith(prefix + "/") else value


@app.get("/fhir/{rtype}", tags=["fhir"])
async def fhir_search(rtype: str, request: Request):
    ctx = await context(request)
    t = fhir.FHIR_TYPES.get(rtype)
    if t is None:
        raise ApiError(404, "not-found", f"Resource type {rtype} is not supported.")
    q = request.query_params
    if "identifier" in q:
        raise ApiError(400, "invalid", "Search by identifier with POST /fhir/Patient/_search (form field identifier), "
                                       "so the identifier never appears in a URL or a log.")
    if rtype == "DocumentReference" and "_content" in q:
        return await fhir_notes_search(request, ctx)
    p = {k: q[k] for k in q}
    if t.choice and p.get(t.choice[0]) not in (None, *t.choice[1]):
        raise ApiError(400, "invalid", f"{t.choice[0]} must be one of: {', '.join(t.choice[1])}.")
    try:
        count = max(1, min(int(p.get("_count", 50)), 100))
    except ValueError:
        raise ApiError(400, "invalid", "_count must be a number.") from None
    patient = unquote_id(_strip_ref(p["patient"], "Patient")) if "patient" in p else (
        unquote_id(p["_id"]) if rtype == "Patient" and "_id" in p else None)

    decision = await authorize(request, ctx, kind="fhir", rtype=rtype, domains=t.domains(p), action="search", patient=patient)
    mask = set(decision.get("mask_tags") or [])
    if patient and "patient_id" in mask:
        raise ApiError(400, "invalid", "Patient filters are not available at de-identified access.")

    where, args = [], []
    for name, col in t.params.items():
        if name in p:
            v = p[name]
            v = unquote_id(_strip_ref(v, fhir.REF_PREFIX.get(name, ""))) if name in fhir.ID_PARAMS else v
            args.append(v)
            where.append(f"t.{col} = ${len(args)}")
    if t.date_param and t.date_param[0] in q:
        try:
            conds = fhir.date_conditions(q.getlist(t.date_param[0]))
        except ValueError as e:
            raise ApiError(400, "invalid", str(e)) from None
        for op, val in conds:
            args.append(val)
            where.append(f"t.{t.date_param[1]} {op} (${len(args)}::text)::timestamptz")
    if "_cursor" in p:
        args.append(decode_cursor(request, p["_cursor"])[0])
        where.append(f"t.id > ${len(args)}")

    join = "" if rtype == "Patient" else ", p.research_id FROM {src} t LEFT JOIN core.patient p ON p.patient_id = t.patient_id"
    src = t.sql(p)
    sql = (f"SELECT t.* FROM {src} t" if rtype == "Patient" else "SELECT t.*" + join.format(src=src)) \
        + f" WHERE {' AND '.join(where) or 'true'} ORDER BY t.id LIMIT {count + 1}"
    async with request.app.state.db.governed(decision.get("row_filter"), ctx.subject) as conn:
        rows = await conn.fetch(sql, *args)
    more = len(rows) > count
    rows = rows[:count]
    entries = [{"fullUrl": f"{request.base_url}fhir/{rtype}/{res['id']}", "resource": res, "search": {"mode": "match"}}
               for res in (t.mapper(dict(r), mask) for r in rows)]
    links = [{"relation": "self", "url": str(request.url)}]
    if more:
        links.append({"relation": "next", "url": str(request.base_url)[:-1] + next_url(request, encode_cursor(request, [rows[-1]["id"]]), "_cursor")})
    await audit(request, ctx, "success", kind="fhir", rtype=rtype, decision=decision, patient=patient, count=len(entries))
    return respond({"resourceType": "Bundle", "type": "searchset", "link": links, "entry": entries}, media_type=FHIR_JSON)


def unquote_id(v: str) -> str:
    return fhir.unfid(v)


@app.get("/fhir/{rtype}/{rid}", tags=["fhir"])
async def fhir_read(rtype: str, rid: str, request: Request):
    ctx = await context(request)
    t = fhir.FHIR_TYPES.get(rtype)
    if t is None:
        raise ApiError(404, "not-found", f"Resource type {rtype} is not supported.")
    if rtype == "DocumentReference" and fhir.note_kind(rid):
        return await fhir_note_read(request, ctx, rid)
    domains = t.domains({})
    first = await authorize(request, ctx, kind="fhir", rtype=rtype, domains=domains, action="read")
    mask = set(first.get("mask_tags") or [])
    rf = dict(first.get("row_filter") or {})
    if ctx.purpose == "ETREAT":
        rf["break_glass"] = True  # the second decision below confirms or refuses the override
    src = t.sql({})
    id_col = "t.research_id" if rtype == "Patient" and "patient_id" in mask else "t.id"
    sql = (f"SELECT t.* FROM {src} t" if rtype == "Patient"
           else f"SELECT t.*, p.research_id FROM {src} t LEFT JOIN core.patient p ON p.patient_id = t.patient_id") \
        + f" WHERE {id_col} = $1"
    async with request.app.state.db.governed(rf, ctx.subject) as conn:
        row = await conn.fetchrow(sql, fhir.unfid(rid))
    if row is None:
        await audit(request, ctx, "success", kind="fhir", rtype=rtype, decision=first, count=0)
        raise ApiError(404, "not-found", f"{rtype}/{rid} was not found or is not visible to you.")
    r = dict(row)
    labels = {"confidentiality": r["confidentiality"], "sensitivity": list(r.get("sensitivity") or [])} if "confidentiality" in r else None
    decision = await authorize(request, ctx, kind="fhir", rtype=rtype, domains=domains, action="read",
                               patient=r.get("patient_id"), labels=labels)
    mask = set(decision.get("mask_tags") or [])
    resource = t.mapper(r, mask)
    await audit(request, ctx, "success", kind="fhir", rtype=rtype, decision=decision, patient=r.get("patient_id"), count=1)
    return respond(resource, media_type=FHIR_JSON)


# Datasets ----------------------------------------------------------------------------------------
async def _dataset(request: Request, name: str) -> Dataset:
    db = request.app.state.db
    await db.refresh_catalogue()
    ds = db.catalogue.get(name)
    if ds is None:
        await db.refresh_catalogue(force=True)
        ds = db.catalogue.get(name)
    if ds is None:
        raise ApiError(404, "not-found", f"Dataset {name} does not exist or is not published.")
    return ds


@app.get("/api/v1/catalog", tags=["datasets"])
async def catalog(request: Request):
    ctx = await context(request)
    db = request.app.state.db
    await db.refresh_catalogue()
    datasets = list(db.catalogue.values())
    sub = ctx.subject.for_policy()
    decisions = await asyncio.gather(*(request.app.state.policy.decide({
        "subject": sub, "action": "search", "purpose": ctx.purpose,
        "resource": {"kind": d.kind, "type": d.name, "domains": d.policy_domains}}) for d in datasets))
    out = []
    for d, dec in zip(datasets, decisions):
        if not dec.get("allow"):
            continue
        mask = set(dec.get("mask_tags") or [])
        cols = [c for c, m in d.columns.items() if not (m["pii_tag"] in mask and m["pii_tag"] not in ("birth_date", "patient_id"))]
        out.append({"dataset": d.name, "kind": d.kind, "access_level": dec.get("level"), "columns": cols,
                    "filterable": [c for c in d.filterable if filter_allowed(d.columns, c, mask)],
                    "time_column": d.time_column, "max_page_size": d.max_page_size})
    await audit(request, ctx, "success", kind="catalog", rtype="catalog", count=len(out))
    return respond({"purpose": ctx.purpose, "datasets": out})


@app.get("/api/v1/datasets/{schema}/{table}", tags=["datasets"])
async def dataset_rows(schema: str, table: str, request: Request):
    ctx = await context(request)
    ds = await _dataset(request, f"{schema}.{table}")
    q = request.query_params
    filters = [(k, v) for k, v in q.multi_items() if k not in RESERVED]
    patient = next((v for k, v in filters if k == "patient_id"), None)
    decision = await authorize(request, ctx, kind=ds.kind, rtype=ds.name, domains=ds.policy_domains, action="search",
                               patient=patient if ds.kind == "dataset" else None)
    mask = set(decision.get("mask_tags") or [])

    wanted = [c.strip() for c in q["columns"].split(",")] if q.get("columns") else list(ds.columns)
    unknown = [c for c in wanted if c not in ds.columns]
    if unknown:
        raise ApiError(400, "invalid", f"Unknown columns: {', '.join(unknown)}.")
    exprs, removed = select_expressions(ds.columns, wanted, mask, quote_ident)
    keys = ds.key_columns or list(ds.columns)[:1]
    exprs += [f"t.{quote_ident(k)} AS __k{i}" for i, k in enumerate(keys)]

    where, args = [], []
    for k, v in filters:
        col, _, op = k.partition("__")
        if col not in ds.filterable or not filter_allowed(ds.columns, col, mask) or (op and op not in OPS):
            raise ApiError(400, "invalid", f"{k} is not a filter you can use on {ds.name}.")
        args.append(v)
        where.append(f"t.{quote_ident(col)} {OPS.get(op, '=')} (${len(args)}::text)::{ds.columns[col]['type']}")
    if q.get("after"):
        values = decode_cursor(request, q["after"])
        lhs, rhs = [], []
        for k, v in zip(keys, values):
            args.append(None if v is None else str(v))
            lhs.append(f"t.{quote_ident(k)}")
            rhs.append(f"(${len(args)}::text)::{ds.columns[k]['type']}")
        where.append(f"({', '.join(lhs)}) > ({', '.join(rhs)})")
    try:
        limit = max(1, min(int(q.get("limit", 100)), ds.max_page_size))
    except ValueError:
        raise ApiError(400, "invalid", "limit must be a number.") from None

    sql = (f"SELECT {', '.join(exprs)} FROM {quote_ident(schema)}.{quote_ident(table)} t "
           f"WHERE {' AND '.join(where) or 'true'} ORDER BY {', '.join('t.' + quote_ident(k) for k in keys)} LIMIT {limit + 1}")
    async with request.app.state.db.governed(decision.get("row_filter"), ctx.subject) as conn:
        rows = await conn.fetch(sql, *args)
    more = len(rows) > limit
    rows = rows[:limit]
    out = [{k: v for k, v in dict(r).items() if not k.startswith("__k")} for r in rows]
    nxt = next_url(request, encode_cursor(request, [rows[-1][f"__k{i}"] for i in range(len(keys))]), "after") if more else None
    await audit(request, ctx, "success", kind=ds.kind, rtype=ds.name, decision=decision, patient=patient, count=len(out))
    return respond({"dataset": ds.name, "access_level": decision.get("level"), "masked_columns": removed,
                    "count": len(out), "next": nxt, "rows": out})


KPIS = {
    "inpatient": ("clinical_inpatient", """
        SELECT month, sum(admissions) AS admissions, sum(discharges) AS discharges,
               round(avg(avg_length_of_stay_days), 2) AS avg_length_of_stay_days,
               round(sum(readmission_rate_pct * admissions) / nullif(sum(admissions) FILTER (WHERE readmission_rate_pct IS NOT NULL), 0), 1) AS readmission_rate_pct
          FROM mart.inpatient_monthly GROUP BY month"""),
    "outpatient": ("clinical_outpatient", """
        SELECT month, sum(visits_scheduled) AS visits_scheduled, sum(visits_completed) AS visits_completed,
               sum(no_shows) AS no_shows,
               round(sum(no_show_rate_pct * visits_due) / nullif(sum(visits_due) FILTER (WHERE no_show_rate_pct IS NOT NULL), 0), 1) AS no_show_rate_pct
          FROM mart.outpatient_monthly GROUP BY month"""),
    "claims": ("claims", """
        SELECT month, sum(claims) AS claims, sum(claims_denied) AS claims_denied,
               round(sum(denial_rate_pct * claims) / nullif(sum(claims) FILTER (WHERE denial_rate_pct IS NOT NULL), 0), 1) AS denial_rate_pct,
               sum(billed) AS billed, sum(approved) AS approved, sum(paid) AS paid
          FROM mart.claims_monthly GROUP BY month"""),
    "finance": ("finance", """
        SELECT month, sum(revenue) AS revenue, sum(expenses) AS expenses, sum(net) AS net,
               sum(budget_revenue) AS budget_revenue, sum(budget_expenses) AS budget_expenses, sum(collections) AS collections
          FROM mart.finance_monthly GROUP BY month"""),
    "sales": ("sales", """
        SELECT month, sum(orders) AS orders, sum(units) AS units, sum(revenue) AS revenue
          FROM mart.sales_monthly GROUP BY month"""),
    "procurement": ("procurement", """
        SELECT month, sum(purchase_orders) AS purchase_orders, sum(spend) AS spend,
               round(avg(avg_lead_time_days), 1) AS avg_lead_time_days
          FROM mart.procurement_monthly GROUP BY month"""),
    # What care costs, by category: consultations, tests, procedures and operations, stays, medicines and the rest.
    "costs": ("finance", """
        SELECT month, sum(total_amount) AS charged,
               sum(total_amount) FILTER (WHERE category = 'consultation') AS consultations,
               sum(total_amount) FILTER (WHERE category IN ('laboratory', 'imaging')) AS tests,
               sum(total_amount) FILTER (WHERE category IN ('procedure', 'theatre')) AS procedures_and_operations,
               sum(total_amount) FILTER (WHERE category IN ('accommodation', 'attendant', 'meals')) AS hospital_stay,
               sum(total_amount) FILTER (WHERE category = 'pharmacy') AS medicines,
               sum(total_amount) FILTER (WHERE category IN ('transport', 'other')) AS other,
               round(sum(total_amount) FILTER (WHERE care_setting = 'outpatient' AND category = 'consultation')
                     / nullif(sum(encounters) FILTER (WHERE care_setting = 'outpatient' AND category = 'consultation'), 0), 2)
                 AS avg_consultation_cost
          FROM mart.cost_by_category_monthly GROUP BY month"""),
    "insurance": ("claims", """
        SELECT quarter AS month, sum(requests) AS preauth_requests, sum(denied) AS preauth_denied,
               round(sum(approval_rate_pct * requests) / nullif(sum(requests) FILTER (WHERE approval_rate_pct IS NOT NULL), 0), 1)
                 AS preauth_approval_rate_pct,
               sum(requested_amount) AS preauth_requested_amount, sum(approved_amount) AS preauth_approved_amount
          FROM mart.preauthorization_quarterly GROUP BY quarter"""),
    "investigations": ("diagnostics", """
        SELECT month, sum(orders) AS orders, sum(cancelled) AS cancelled,
               round(sum(abnormal_pct * orders) / nullif(sum(orders) FILTER (WHERE abnormal_pct IS NOT NULL), 0), 1) AS abnormal_pct,
               round(sum(median_turnaround_hours * orders) / nullif(sum(orders) FILTER (WHERE median_turnaround_hours IS NOT NULL), 0), 1)
                 AS turnaround_hours
          FROM mart.investigations_monthly GROUP BY month"""),
    "theatre": ("clinical_inpatient", """
        SELECT month, sum(bookings) AS bookings, sum(completed) AS completed,
               sum(cancelled_or_postponed) AS cancelled_or_postponed,
               round(sum(cancellation_rate_pct * bookings) / nullif(sum(bookings) FILTER (WHERE cancellation_rate_pct IS NOT NULL), 0), 1)
                 AS cancellation_rate_pct,
               sum(hours_operating) AS hours_operating
          FROM mart.theatre_monthly GROUP BY month"""),
    "pharmacy": ("pharmacy", """
        SELECT month, sum(prescriptions) AS prescriptions, sum(dispensed) AS dispensed, sum(not_dispensed) AS not_dispensed,
               round(sum(fill_rate_pct * prescriptions) / nullif(sum(prescriptions) FILTER (WHERE fill_rate_pct IS NOT NULL), 0), 1)
                 AS fill_rate_pct,
               sum(dispensed_value) AS dispensed_value
          FROM mart.pharmacy_dispensing_monthly GROUP BY month"""),
    "operations": ("operations", """
        SELECT u.month, u.utility_cost, u.electricity_kwh, s.staffing_fill_rate_pct
          FROM (SELECT month, sum(cost) AS utility_cost, sum(quantity) FILTER (WHERE utility = 'electricity') AS electricity_kwh
                  FROM mart.operations_utilities_monthly GROUP BY month) u
          FULL JOIN (SELECT month, round(100.0 * sum(worked_shifts) / nullif(sum(planned_shifts), 0), 1) AS staffing_fill_rate_pct
                       FROM mart.operations_staffing_monthly GROUP BY month) s USING (month)"""),
}


@app.get("/api/v1/kpis/{area}", tags=["datasets"])
async def kpis(area: str, request: Request):
    ctx = await context(request)
    if area not in KPIS:
        raise ApiError(404, "not-found", f"No KPIs for {area}. Choose one of: {', '.join(KPIS)}.")
    domain, sql = KPIS[area]
    decision = await authorize(request, ctx, kind="aggregate", rtype=f"kpi.{area}", domains=[domain], action="search")
    cache = request.app.state.cache
    key = f"kpi:{area}"
    cached = await cache.get(key)
    if cached is None:
        async with request.app.state.db.pool.acquire() as conn:
            rows = await conn.fetch(f"SELECT * FROM ({sql}) k WHERE month >= date_trunc('month', now()) - interval '12 months' ORDER BY month")
        cached = json.dumps(jsonable_encoder([dict(r) for r in rows]))
        await cache.set(key, cached, ex=settings().kpi_cache_ttl_s)
    data = json.loads(cached)
    await audit(request, ctx, "success", kind="aggregate", rtype=f"kpi.{area}", decision=decision, count=len(data))
    return respond({"area": area, "months": data})


# Readmission risk (pilot week 3) --------------------------------------------------------------------------
# POST /fhir/Encounter/{id}/$readmission-risk scores one finished stay with the approved model and stores the result
# as a RiskAssessment (GET /fhir/RiskAssessment). Checked like a read of that patient's record, twice (before the
# query, then with the patient's consent and the stay's labels), and only for care: the purpose must be TREAT or
# ETREAT. The features come from serving.readmission_features_live under the caller's row-level security.
CARE_PURPOSES = {"TREAT", "ETREAT"}
RISK_DOMAINS = ["core", "clinical_inpatient", "clinical_outpatient"]
INSERT_RISK = """INSERT INTO serving.risk_assessment (assessment_id, encounter_id, patient_id, facility_id, model_name,
                     model_version, model_approved, score, threshold, flagged, features, requested_by, purpose, request_id,
                     created_at)
                 VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11::jsonb, $12, $13, $14, $15)"""
# No RETURNING: it would apply the read policy to the new row, and this write connection has no session context.


@app.post("/fhir/Encounter/{rid}/$readmission-risk", tags=["fhir"], status_code=201)
async def readmission_risk(rid: str, request: Request):
    ctx = await context(request)
    if ctx.purpose not in CARE_PURPOSES:
        reasons = [f"readmission risk is for care only (purpose TREAT or ETREAT), not {ctx.purpose}"]
        await audit(request, ctx, "denied", kind="fhir", rtype="RiskAssessment", reasons=reasons)
        raise Denied(reasons)
    encounter = fhir.unfid(rid)
    first = await authorize(request, ctx, kind="fhir", rtype="RiskAssessment", domains=RISK_DOMAINS, action="read")
    if "patient_id" in set(first.get("mask_tags") or []):
        reasons = ["a risk score is about an identified patient: not available at de-identified access"]
        await audit(request, ctx, "denied", kind="fhir", rtype="RiskAssessment", decision=first, reasons=reasons)
        raise Denied(reasons)
    rf = dict(first.get("row_filter") or {})
    if ctx.purpose == "ETREAT":
        rf["break_glass"] = True  # confirmed or refused by the second decision below
    async with request.app.state.db.governed(rf, ctx.subject) as conn:
        stay = await conn.fetchrow("SELECT encounter_id, patient_id, facility_id, confidentiality, sensitivity "
                                   "FROM clinical_inpatient.admission WHERE encounter_id = $1", encounter)
        features = await conn.fetchrow("SELECT * FROM serving.readmission_features_live WHERE encounter_id = $1",
                                       encounter) if stay else None
    if stay is None:
        await audit(request, ctx, "success", kind="fhir", rtype="RiskAssessment", decision=first, count=0)
        raise ApiError(404, "not-found", f"Encounter/{rid} was not found or is not visible to you.")
    labels = {"confidentiality": stay["confidentiality"], "sensitivity": list(stay["sensitivity"] or [])}
    decision = await authorize(request, ctx, kind="fhir", rtype="RiskAssessment", domains=RISK_DOMAINS, action="read",
                               patient=stay["patient_id"], labels=labels)
    if features is None:
        raise ApiError(422, "invalid", "Only finished hospital stays can be scored: discharged, and not deceased or "
                                       "transferred to another hospital.")
    model = await request.app.state.model.get()
    feats = {k: (float(v) if hasattr(v, "as_tuple") else v) for k, v in dict(features).items()}  # Decimal -> float
    score = await request.app.state.model.score(model, feats)
    row = {"id": str(uuid.uuid4()), "encounter_id": stay["encounter_id"], "patient_id": stay["patient_id"],
           "facility_id": stay["facility_id"], "model_name": model.name, "model_version": model.version,
           "model_approved": model.approved, "score": score, "threshold": model.threshold,
           "flagged": score >= model.threshold, "created_at": datetime.now(timezone.utc)}
    async with request.app.state.db.pool.acquire() as conn:
        await conn.execute(
            INSERT_RISK, row["id"], row["encounter_id"], row["patient_id"], row["facility_id"], row["model_name"],
            row["model_version"], row["model_approved"], row["score"], row["threshold"], row["flagged"],
            json.dumps({f: feats.get(f) for f in model.features}, default=str), ctx.subject.id, ctx.purpose,
            ctx.request_id, row["created_at"])
    await audit(request, ctx, "success", kind="fhir", rtype="RiskAssessment", decision=decision,
                patient=stay["patient_id"], count=1)
    resource = fhir.map_risk_assessment({**row, **labels}, set(decision.get("mask_tags") or []))
    return respond(resource, 201, FHIR_JSON)


# Search over clinical notes (phase 3) --------------------------------------------------------------
# Two ways in, one path: GET /api/v1/notes/search (ranked, with highlighted snippets) and the standard FHIR
# GET /fhir/DocumentReference?_content=... and /fhir/DocumentReference/<note id>. Both are authorised as a FHIR
# DocumentReference search or read on the notes' domains, so they need user/DocumentReference scopes, and both are
# refused where the access level masks free text (coded, masked, de-identified): matching on hidden text would
# reveal it. Row-level security applies underneath, as for every FHIR read.
NOTE_TYPES = {kind: domain for kind, (_, domain, _) in fhir.NOTE_KINDS.items()}
NOTE_COLUMNS = "n.note_id, n.note_type, n.patient_id, n.encounter_id, n.facility_id, n.written_at"


async def _authorize_notes(request: Request, ctx: Ctx, types: list[str], action: str, patient: str | None) -> dict:
    domains = sorted({NOTE_TYPES[t] for t in types})
    decision = await authorize(request, ctx, kind="fhir", rtype="DocumentReference", domains=domains, action=action,
                               patient=patient)
    if "free_text" in set(decision.get("mask_tags") or []):
        reasons = [f"note text is masked at access level {decision.get('level')}, so it cannot be searched or read"]
        await audit(request, ctx, "denied", kind="fhir", rtype="DocumentReference", decision=decision, patient=patient,
                    reasons=reasons)
        raise Denied(reasons)
    return decision


async def _search_notes(request: Request, ctx: Ctx, decision: dict, text: str, types: list[str], patient: str | None,
                        count: int, offset: int, extra_columns: str) -> tuple[list, bool]:
    args: list = [text, types]
    where = "n.tsv @@ query AND n.note_type = ANY($2::text[])"
    if patient:
        args.append(patient)
        where += " AND n.patient_id = $3"
    sql = f"""SELECT {NOTE_COLUMNS}, {extra_columns}, round(ts_rank(n.tsv, query)::numeric, 4) AS score
                FROM search.clinical_note n, websearch_to_tsquery('english', $1) query
               WHERE {where}
               ORDER BY score DESC, n.written_at DESC, n.note_id
               LIMIT {count + 1} OFFSET {offset}"""
    async with request.app.state.db.governed(decision.get("row_filter"), ctx.subject) as conn:
        rows = await conn.fetch(sql, *args)
    return [dict(r) for r in rows[:count]], len(rows) > count


def _note_query(q) -> tuple[str, list[str], int, str | None]:
    text = (q.get("q") or q.get("_content") or "").strip()
    if not 2 <= len(text) <= 200:
        raise ApiError(400, "invalid", "The words to search for must be 2 to 200 characters.")
    types = [t for t in (q.get("type") or "").split(",") if t] or list(NOTE_TYPES)
    if any(t not in NOTE_TYPES for t in types):
        raise ApiError(400, "invalid", f"type must be one or more of: {', '.join(NOTE_TYPES)}.")
    try:
        count = max(1, min(int(q.get("_count", 20)), 100))
    except ValueError:
        raise ApiError(400, "invalid", "_count must be a number.") from None
    patient = unquote_id(_strip_ref(q["patient"], "Patient")) if q.get("patient") else None
    return text, types, count, patient


@app.get("/api/v1/notes/search", tags=["notes"])
async def notes_search(request: Request):
    """Full-text search over discharge summaries, admission and visit notes and report conclusions."""
    ctx = await context(request)
    q = request.query_params
    text, types, count, patient = _note_query(q)
    decision = await _authorize_notes(request, ctx, types, "search", patient)
    offset = int(decode_cursor(request, q["_cursor"])[0]) if q.get("_cursor") else 0
    rows, more = await _search_notes(request, ctx, decision, text, types, patient, count, offset,
                                     "ts_headline('english', n.body, query, 'MaxFragments=2, MinWords=5, MaxWords=25, "
                                     "StartSel=**, StopSel=**') AS snippet")
    results = [{"note": r["note_id"], "type": r["note_type"], "written_at": r["written_at"], "facility": r["facility_id"],
                "patient": f"Patient/{fhir.fid(r['patient_id'])}",
                "encounter": f"Encounter/{fhir.fid(r['encounter_id'])}" if r["encounter_id"] else None,
                "snippet": r["snippet"], "score": r["score"]} for r in rows]
    nxt = next_url(request, encode_cursor(request, [offset + count]), "_cursor") if more else None
    await audit(request, ctx, "success", kind="fhir", rtype="DocumentReference", decision=decision, patient=patient,
                count=len(results))
    return respond({"query": text, "types": types, "count": len(results), "results": results, "next": nxt})


async def fhir_notes_search(request: Request, ctx: Ctx):
    """GET /fhir/DocumentReference?_content=...: the same search, as a FHIR searchset of DocumentReference."""
    q = request.query_params
    text, types, count, patient = _note_query(q)
    decision = await _authorize_notes(request, ctx, types, "search", patient)
    offset = int(decode_cursor(request, q["_cursor"])[0]) if q.get("_cursor") else 0
    rows, more = await _search_notes(request, ctx, decision, text, types, patient, count, offset, "n.body")
    mask = set(decision.get("mask_tags") or [])
    entries = [{"fullUrl": f"{request.base_url}fhir/DocumentReference/{fhir.fid(r['note_id'])}",
                "resource": fhir.map_note(r, mask), "search": {"mode": "match", "score": float(r["score"])}} for r in rows]
    links = [{"relation": "self", "url": str(request.url)}]
    if more:
        links.append({"relation": "next", "url": str(request.base_url)[:-1] + next_url(request, encode_cursor(request, [offset + count]), "_cursor")})
    await audit(request, ctx, "success", kind="fhir", rtype="DocumentReference", decision=decision, patient=patient,
                count=len(entries))
    return respond({"resourceType": "Bundle", "type": "searchset", "link": links, "entry": entries}, media_type=FHIR_JSON)


async def fhir_note_read(request: Request, ctx: Ctx, rid: str):
    """GET /fhir/DocumentReference/<note id>: one note. Checked twice, like every read: before the query, and again
    with the patient once the row (visible under row-level security) is known."""
    kind = fhir.note_kind(rid)
    first = await _authorize_notes(request, ctx, [kind], "read", None)
    async with request.app.state.db.governed(first.get("row_filter"), ctx.subject) as conn:
        row = await conn.fetchrow(f"SELECT {NOTE_COLUMNS}, n.body FROM search.clinical_note n WHERE n.note_id = $1",
                                  fhir.note_id(rid))
    if row is None:
        await audit(request, ctx, "success", kind="fhir", rtype="DocumentReference", decision=first, count=0)
        raise ApiError(404, "not-found", f"DocumentReference/{rid} was not found or is not visible to you.")
    r = dict(row)
    decision = await _authorize_notes(request, ctx, [kind], "read", r["patient_id"])
    await audit(request, ctx, "success", kind="fhir", rtype="DocumentReference", decision=decision,
                patient=r["patient_id"], count=1)
    return respond(fhir.map_note(r, set(decision.get("mask_tags") or [])), media_type=FHIR_JSON)


AUDIT_INDICES = {"api": "hdw-api-audit-*", "database": "hdw-pgaudit-*"}


@app.get("/api/v1/audit/search", tags=["audit"])
async def audit_search_all(request: Request):
    """Searches the whole audit trail in OpenSearch (profile audit-search): the Data API's audit events and the
    database session audit (pgAudit), with free text. Auditors only (the policy's audit kind); the search itself is
    audited. Parameters: q (words, AND), source (api, database or all), subject (API subject or database login),
    patient, outcome, since, until (ISO dates), limit (at most 500)."""
    ctx = await context(request)
    decision = await authorize(request, ctx, kind="audit", rtype="AuditEvent", domains=["audit"], action="search")
    s, q = settings(), request.query_params
    if not s.opensearch_url:
        raise ApiError(503, "unavailable", "Audit search is not set up here (profile audit-search).")
    source = q.get("source", "all")
    if source not in ("api", "database", "all"):
        raise ApiError(400, "invalid", "source must be api, database or all.")
    try:
        limit = max(1, min(int(q.get("limit", 100)), 500))
    except ValueError:
        raise ApiError(400, "invalid", "limit must be a number.") from None
    must = [{"range": {"@timestamp": {k: v for k, v in (("gte", q.get("since")), ("lte", q.get("until"))) if v}}}] \
        if q.get("since") or q.get("until") else []
    if q.get("q"):
        must.append({"simple_query_string": {"query": q["q"], "default_operator": "and"}})
    if q.get("subject"):
        must.append({"bool": {"should": [{"term": {"subject_id.keyword": q["subject"]}}, {"term": {"user.keyword": q["subject"]}}],
                              "minimum_should_match": 1}})
    for param, field in (("patient", "patient_id.keyword"), ("outcome", "outcome.keyword")):
        if q.get(param):
            must.append({"term": {field: q[param]}})
    index = ",".join(AUDIT_INDICES.values()) if source == "all" else AUDIT_INDICES[source]
    body = {"size": limit, "sort": [{"@timestamp": "desc"}], "query": {"bool": {"must": must or [{"match_all": {}}]}}}
    try:
        async with httpx.AsyncClient(verify=s.opensearch_ca or True, timeout=15,
                                     auth=(s.opensearch_user, s.opensearch_password)) as client:
            r = await client.post(f"{s.opensearch_url}/{index}/_search?ignore_unavailable=true&allow_no_indices=true", json=body)
    except httpx.HTTPError:
        raise ApiError(503, "unavailable", "Audit search (OpenSearch) did not answer.") from None
    if r.status_code != 200:
        raise ApiError(502, "upstream", f"Audit search refused the query ({r.status_code}).")
    hits = r.json()["hits"]
    events = [{"source": "database" if h["_index"].startswith("hdw-pgaudit") else "api", **h["_source"]} for h in hits["hits"]]
    await audit(request, ctx, "success", kind="audit", rtype="AuditSearch", decision=decision, count=len(events),
                reasons=[f"audit search: source={source}" + (f", q={q['q'][:100]}" if q.get("q") else "")])
    return respond({"total": hits["total"]["value"], "count": len(events), "events": events})


@app.get("/api/v1/audit", tags=["audit"])
async def audit_search(request: Request):
    ctx = await context(request)
    decision = await authorize(request, ctx, kind="audit", rtype="AuditEvent", domains=["audit"], action="search")
    q = request.query_params
    where, args = [], []
    for col in ("subject_id", "patient_id", "outcome", "purpose"):
        if q.get(col):
            args.append(q[col])
            where.append(f"{col} = ${len(args)}")
    if q.get("alerts"):
        args.append(f"%{q['alerts']}%")
        where.append(f"alerts LIKE ${len(args)}")
    args.append(q.get("since") or "1970-01-01")
    where.append(f"recorded_at >= (${len(args)}::text)::timestamptz")
    limit = max(1, min(int(q.get("limit", 100)), 500))
    async with request.app.state.db.pool.acquire() as conn:
        rows = await conn.fetch(f"SELECT * FROM audit.audit_event WHERE {' AND '.join(where)} ORDER BY recorded_at DESC LIMIT {limit}", *args)
    out = [dict(r) for r in rows]
    await audit(request, ctx, "success", kind="audit", rtype="AuditEvent", decision=decision, count=len(out))
    return respond({"count": len(out), "events": out})
