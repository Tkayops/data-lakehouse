"""Retention for the raw archive (checklist 2.8). Run by the archiver once a day, between batches, so it never races an
append; or on demand:
    docker compose --profile core --profile pipeline run --rm --entrypoint python archiver retention.py [--dry-run]

1. Reads the period for raw.cdc_events from governance.retention_policy (db/migrations/023_retention.sql).
2. Deletes the rows archived before now - period (whole days, as the table is partitioned by archive day).
3. Expires snapshots older than SNAPSHOT_DAYS, so deleted rows stop being reachable by time travel.
4. Deletes data and manifest files no remaining snapshot references (pyiceberg only drops them from the metadata),
   so the deleted rows are gone from object storage too. Old metadata files are removed by Iceberg itself
   (write.metadata.delete-after-commit.enabled).
Each run is recorded in audit.pipeline_run (pipeline raw_retention).
"""
import datetime as dt
import json
import os
import sys
import uuid
from urllib.parse import urlsplit

from pyarrow import fs
from pyiceberg.expressions import LessThan
from sqlalchemy import create_engine, text

from lakehouse import TABLE, catalog, table

SNAPSHOT_DAYS = 7          # time travel kept for recovery; deleted rows are physically gone within this many days
MIN_FILE_AGE = dt.timedelta(hours=1)
METADATA_PROPS = {"write.metadata.delete-after-commit.enabled": "true", "write.metadata.previous-versions-max": "50"}


def period(engine) -> dt.timedelta:
    with engine.connect() as c:
        seconds = c.execute(text("SELECT extract(epoch FROM keep) FROM governance.retention_policy "
                                 "WHERE item = 'raw.cdc_events'")).scalar()
    if seconds is None:
        raise RuntimeError("no retention period for raw.cdc_events in governance.retention_policy")
    return dt.timedelta(seconds=float(seconds))


def object_store() -> fs.S3FileSystem:
    ep = urlsplit(os.environ["HDW_S3_ENDPOINT"])
    return fs.S3FileSystem(endpoint_override=ep.netloc, scheme=ep.scheme or "http", region="us-east-1",
                           access_key=os.environ["AWS_ACCESS_KEY_ID"], secret_key=os.environ["AWS_SECRET_ACCESS_KEY"])


def referenced_files(tbl) -> set[str]:
    """Every data file, manifest and manifest list a remaining snapshot can still read."""
    io, keep, read = tbl.io, set(), set()
    for snap in tbl.snapshots():
        keep.add(snap.manifest_list)
        for manifest in snap.manifests(io):
            if manifest.manifest_path in read:
                continue  # snapshots share most manifests: read each once
            read.add(manifest.manifest_path)
            keep.add(manifest.manifest_path)
            for entry in manifest.fetch_manifest_entry(io, discard_deleted=True):
                keep.add(entry.data_file.file_path)
    return {p.split("://", 1)[-1] for p in keep}


def remove_unreferenced(tbl, store: fs.S3FileSystem, dry_run: bool) -> int:
    keep = referenced_files(tbl)
    root = tbl.location().split("://", 1)[-1]
    now, removed = dt.datetime.now(dt.timezone.utc), 0
    for sub in ("data", "metadata"):
        try:
            infos = store.get_file_info(fs.FileSelector(f"{root}/{sub}", recursive=True))
        except FileNotFoundError:
            continue
        for f in infos:
            if f.type != fs.FileType.File or not f.path.endswith((".parquet", ".avro")) or f.path in keep:
                continue
            if f.mtime is not None and now - f.mtime.astimezone(dt.timezone.utc) < MIN_FILE_AGE:
                continue  # possibly written by a commit still in flight
            if not dry_run:
                store.delete_file(f.path)
            removed += 1
    return removed


def record(engine, run_id, started, status, details):
    with engine.begin() as c:
        c.execute(text("INSERT INTO audit.pipeline_run (run_id, pipeline, started_at, finished_at, status, details) "
                       "VALUES (:id, 'raw_retention', :started, now(), :status, CAST(:details AS jsonb))"),
                  {"id": run_id, "started": started, "status": status, "details": json.dumps(details, default=str)})


def run(dry_run: bool = False, ident=TABLE, keep: dt.timedelta | None = None,
        snapshot_age: dt.timedelta = dt.timedelta(days=SNAPSHOT_DAYS)) -> dict:
    """ident, keep and snapshot_age are for testing on a scratch table; the archiver uses the defaults."""
    engine = create_engine(os.environ["ICEBERG_CATALOG_URI"])
    started, run_id = dt.datetime.now(dt.timezone.utc), f"raw_retention:{uuid.uuid4()}"
    load = (lambda: table(catalog())) if ident == TABLE else (lambda: catalog().load_table(ident))
    try:
        tbl = load()
        if any(tbl.properties.get(k) != v for k, v in METADATA_PROPS.items()) and not dry_run:
            with tbl.transaction() as tx:
                tx.set_properties(METADATA_PROPS)
        cutoff = (started - (keep or period(engine))).replace(hour=0, minute=0, second=0, microsecond=0)
        old = len(tbl.scan(row_filter=LessThan("archived_at", cutoff.isoformat()), selected_fields=("kafka_offset",))
                  .to_arrow())
        if old and not dry_run:
            tbl.delete(delete_filter=LessThan("archived_at", cutoff.isoformat()))
        snapshots_before = len(tbl.snapshots())
        if not dry_run:
            tbl.maintenance.expire_snapshots().older_than(dt.datetime.now(dt.timezone.utc) - snapshot_age).commit()
            tbl = load()
        details = {"older_than": cutoff.isoformat(), "rows_deleted": old,
                   "snapshots_expired": snapshots_before - len(tbl.snapshots()),
                   "files_removed": remove_unreferenced(tbl, object_store(), dry_run), "dry_run": dry_run}
        status = "success"
    except Exception as e:  # recorded, then raised
        details, status = {"error": f"{e.__class__.__name__}: {e}"[:500], "dry_run": dry_run}, "failed"
    if not dry_run and ident == TABLE:
        record(engine, run_id, started, status, details)
    print(f"raw retention: {status} {json.dumps(details, default=str)}", flush=True)
    if status != "success":
        raise RuntimeError(details["error"])
    return details


if __name__ == "__main__":
    try:
        run(dry_run="--dry-run" in sys.argv)
    except RuntimeError:
        sys.exit(1)
