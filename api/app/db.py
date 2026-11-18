"""Database access. Every governed query runs in a read-only transaction that first sets the
session context row-level security reads (docs/CONTRACT.md). Missing settings mean no rows."""
import asyncio
import json
import time
from contextlib import asynccontextmanager
from dataclasses import dataclass

import asyncpg

from .auth import Subject
from .config import Settings


def quote_ident(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


def context_settings(row_filter: dict | None, subject: Subject) -> dict[str, str]:
    rf = row_filter or {}
    actors = [subject.id] + ([subject.org_id] if subject.org_id else [])
    return {
        "app.purpose": rf.get("purpose") or "",
        "app.actor_ids": ",".join(actors),
        "app.facility_ids": ",".join(rf["facility_ids"]) if rf.get("facility_ids") else "*",
        "app.payer_org": rf.get("payer_org") or "*",
        "app.max_confidentiality": rf.get("max_confidentiality") or "N",
        "app.sensitivity": ",".join(rf.get("sensitivity") or []),
        "app.consent_permit_org": rf.get("consent_permit_org") or "*",
        "app.break_glass": "true" if rf.get("break_glass") else "false",
    }


@dataclass
class Dataset:
    name: str
    domain: str
    kind: str
    source_domains: list[str]
    key_columns: list[str]
    time_column: str | None
    filterable: list[str]
    max_page_size: int
    columns: dict[str, dict]  # name -> {"type": ..., "pii_tag": ...}, in table order

    @property
    def policy_domains(self) -> list[str]:
        return self.source_domains if self.kind == "aggregate" else [self.domain]



async def _init_connection(conn):
    """Decode json columns (json_agg results such as claim lines and medicine ingredients) into Python objects;
    asyncpg returns them as strings otherwise."""
    await conn.set_type_codec("json", encoder=json.dumps, decoder=json.loads, schema="pg_catalog")


class Database:
    def __init__(self, s: Settings):
        self.s = s
        self.pool: asyncpg.Pool | None = None
        self.read_pool: asyncpg.Pool | None = None
        self.catalogue: dict[str, Dataset] = {}
        self._catalogue_at = 0.0
        self._lock = asyncio.Lock()

    async def start(self):
        settings = {"application_name": "hdw-api", "statement_timeout": str(self.s.statement_timeout_ms)}
        if self.s.hdw_column_key:  # sent at connection start, so it never appears in a statement or the pgAudit log
            settings["hdw.column_key"] = self.s.hdw_column_key
        common = dict(min_size=1, max_size=10, init=_init_connection, server_settings=settings)
        self.pool = await asyncpg.create_pool(self.s.db_dsn, **common)
        self.read_pool = (await asyncpg.create_pool(self.s.db_read_dsn, **common)
                          if self.s.db_read_dsn and self.s.db_read_dsn != self.s.db_dsn else self.pool)
        await self.refresh_catalogue()

    async def close(self):
        if self.read_pool is not None and self.read_pool is not self.pool:
            await self.read_pool.close()
        if self.pool is not None:
            await self.pool.close()

    @asynccontextmanager
    async def governed(self, row_filter: dict | None, subject: Subject):
        """Read-only transaction on the read replica with row-level security context applied."""
        ctx = context_settings(row_filter, subject)
        async with self.read_pool.acquire() as conn:
            async with conn.transaction(readonly=True):
                await conn.execute(
                    "SELECT " + ", ".join(f"set_config('{k}', ${i}, true)" for i, k in enumerate(ctx, 1)),
                    *ctx.values())
                yield conn

    async def ping(self) -> bool:
        try:
            async with self.pool.acquire() as conn:
                return await conn.fetchval("SELECT 1") == 1
        except Exception:
            return False

    async def refresh_catalogue(self, force: bool = False):
        if not force and time.monotonic() - self._catalogue_at < self.s.catalogue_refresh_s:
            return
        async with self._lock:
            async with self.pool.acquire() as conn:
                ds = await conn.fetch("SELECT * FROM governance.dataset WHERE published ORDER BY dataset")
                cols = await conn.fetch("SELECT * FROM governance.dataset_column ORDER BY dataset, ordinal")
            by_ds: dict[str, dict] = {}
            for c in cols:
                by_ds.setdefault(c["dataset"], {})[c["column_name"]] = {"type": c["data_type"], "pii_tag": c["pii_tag"]}
            self.catalogue = {
                d["dataset"]: Dataset(d["dataset"], d["domain"], d["kind"], list(d["source_domains"]),
                                      list(d["key_columns"]), d["time_column"], list(d["filterable_columns"]),
                                      d["max_page_size"], by_ds.get(d["dataset"], {}))
                for d in ds}
            self._catalogue_at = time.monotonic()

    async def consents(self, patient_id: str, cache) -> list[dict]:
        """Consents for one patient in OPA input shape, via the Valkey cache."""
        key = f"consent:{patient_id}"
        cached = await cache.get(key)
        if cached is not None:
            return json.loads(cached)
        async with self.pool.acquire() as conn:
            rows = await conn.fetch(
                "SELECT status, provision_type, purposes, actors, period_start, period_end "
                "FROM governance.consent WHERE patient_id = $1", patient_id)
        out = [{"status": r["status"],
                "provision": {"type": r["provision_type"], "purpose": list(r["purposes"]), "actor": list(r["actors"])},
                "period": {"start": r["period_start"].isoformat(),
                           "end": r["period_end"].isoformat() if r["period_end"] else None}} for r in rows]
        await cache.set(key, json.dumps(out), ex=self.s.consent_cache_ttl_s)
        return out
