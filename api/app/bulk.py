"""FHIR Bulk Data export ($export, async pattern): job state in Valkey, NDJSON files on the exports volume.

A job belongs to the subject who started it: only they can poll it, download its files or cancel it. Jobs and their
files expire after export_ttl_h hours. The API runs several workers, so all state is shared: the worker that took the
kick-off runs the job; any worker answers status, download and cancel.
"""
import json
import os
import shutil
import time
import uuid
from datetime import datetime, timezone

STATUS_KEY = "export:{}"
ACTIVE_KEY = "export:active:{}"   # one running export per subject


def new_id() -> str:
    return uuid.uuid4().hex


def job_dir(root: str, job_id: str) -> str:
    return os.path.join(root, job_id)


async def load(cache, job_id: str) -> dict | None:
    raw = await cache.get(STATUS_KEY.format(job_id))
    return json.loads(raw) if raw else None


async def save(cache, job: dict, ttl_s: int):
    await cache.set(STATUS_KEY.format(job["id"]), json.dumps(job), ex=ttl_s)


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def remove_files(root: str, job_id: str):
    shutil.rmtree(job_dir(root, job_id), ignore_errors=True)


def sweep(root: str, ttl_s: int):
    """Deletes the files of jobs older than the time-to-live (their state has expired from Valkey by then)."""
    try:
        entries = list(os.scandir(root))
    except FileNotFoundError:
        return
    cutoff = time.time() - ttl_s
    for e in entries:
        if e.is_dir() and e.stat().st_mtime < cutoff:
            shutil.rmtree(e.path, ignore_errors=True)


def outcome_line(rtype: str, reasons: list[str]) -> str:
    """One OperationOutcome per type the subject may not export (listed under `error` in the manifest)."""
    issues = [{"severity": "error", "code": "forbidden", "diagnostics": f"{rtype}: access denied by policy."}]
    issues += [{"severity": "information", "code": "informational", "diagnostics": r} for r in reasons]
    return json.dumps({"resourceType": "OperationOutcome", "issue": issues})
