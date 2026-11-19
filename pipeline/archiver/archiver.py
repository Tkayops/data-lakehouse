"""Raw archive: copies every change event on the src.* Kafka topics (Debezium) and every polled row on the nifi.*
topics (NiFi, migration 031) into the Iceberg table raw.cdc_events.

At-least-once: Kafka offsets are committed only after the Iceberg commit succeeds. If a batch is ever written twice,
(topic, kafka_partition, kafka_offset) identifies the duplicate.

National IDs are sealed before they are written (sealing.py, migration 024). Once a day, between batches, it
applies the archive's retention period (retention.py).
"""
import asyncio
import datetime as dt
import json
import os
import time

import pyarrow as pa
from aiokafka import AIOKafkaConsumer

import retention
import sealing
from lakehouse import ARROW, catalog, table

BATCH_MAX, WAIT_MS = 5000, 5000
RETENTION_EVERY_S = 24 * 3600


def nifi_row(msg, now):
    """A NiFi topic, nifi.<schema>.<table>: each message is one row as it stood when polled (plain JSON, keyed by the
    row's primary key). Polling cannot tell an insert from an update, so op is "r", a read, as in a snapshot."""
    _, schema, tbl = msg.topic.split(".", 2)
    after = json.loads(msg.value)
    ts = after.get("updated_at")
    when = None
    if isinstance(ts, str) and ts.isdigit():
        ts = int(ts)
    if isinstance(ts, (int, float)):        # epoch milliseconds
        when = dt.datetime.fromtimestamp(ts / 1000, dt.timezone.utc)
    elif isinstance(ts, str):
        when = dt.datetime.fromisoformat(ts.replace("Z", "+00:00"))
    return {"topic": msg.topic, "kafka_partition": msg.partition, "kafka_offset": msg.offset,
            "source_schema": schema, "source_table": tbl, "op": "r", "source_ts": when,
            "record_key": json.dumps({"key": msg.key.decode()}) if msg.key else None,
            "before": None, "after": json.dumps(after), "archived_at": now}


def row(msg, now):
    if msg.topic.startswith("nifi."):
        return nifi_row(msg, now)
    value = json.loads(msg.value)
    p = value.get("payload", value)
    src = p.get("source") or {}
    key = json.loads(msg.key).get("payload") if msg.key else None
    ts = src.get("ts_ms")
    return {"topic": msg.topic, "kafka_partition": msg.partition, "kafka_offset": msg.offset,
            "source_schema": src.get("schema"), "source_table": src.get("table"), "op": p.get("op"),
            "source_ts": dt.datetime.fromtimestamp(ts / 1000, dt.timezone.utc) if ts else None,
            "record_key": json.dumps(key) if key is not None else None,
            "before": json.dumps(p.get("before")) if p.get("before") is not None else None,
            "after": json.dumps(p.get("after")) if p.get("after") is not None else None,
            "archived_at": now}


async def main():
    tbl = table(catalog())
    eng = sealing.engine()
    fields = sealing.sealed_fields(eng)
    consumer = AIOKafkaConsumer(bootstrap_servers=os.environ["KAFKA_BOOTSTRAP"], group_id="hdw-archiver",
                                enable_auto_commit=False, auto_offset_reset="earliest", metadata_max_age_ms=30000)
    consumer.subscribe(pattern=r"^(src|nifi)\..*")
    await consumer.start()
    print("archiver: started", flush=True)
    next_retention = time.monotonic() + 60  # first run a minute after start, then daily
    try:
        while True:
            if time.monotonic() >= next_retention:
                next_retention = time.monotonic() + RETENTION_EVERY_S
                try:
                    await asyncio.to_thread(retention.run)
                except Exception as e:  # recorded in audit.pipeline_run; archiving goes on
                    print(f"archiver: retention failed: {e}", flush=True)
                tbl = table(catalog())  # retention committed new metadata
                fields = sealing.sealed_fields(eng)
            batch = await consumer.getmany(timeout_ms=WAIT_MS, max_records=BATCH_MAX)
            if not batch:
                continue
            now = dt.datetime.now(dt.timezone.utc)
            rows = [row(m, now) for msgs in batch.values() for m in msgs if m.value is not None]  # skip tombstones
            await asyncio.to_thread(sealing.seal_rows, eng, fields, rows)
            if rows:
                await asyncio.to_thread(tbl.append, pa.Table.from_pylist(rows, schema=ARROW))
            await consumer.commit()
            print(f"archiver: archived {len(rows)} events", flush=True)
    finally:
        await consumer.stop()


if __name__ == "__main__":
    asyncio.run(main())
