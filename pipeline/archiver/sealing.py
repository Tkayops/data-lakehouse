"""Seals national IDs in the raw archive (migration 024), as the staging trigger does in the warehouse.

The fields come from governance.sealed_column (staging table <schema>_<table> = topic src.<schema>.<table>), and
governance.seal() does the sealing with the column key pair's public half, so the archiver holds no secret.

Run once to seal what the archive already holds (then old snapshots and their files are removed, so no plain copy
stays in object storage):
    docker compose --profile core --profile pipeline run --rm --entrypoint python archiver sealing.py
"""
import datetime as dt
import json
import os

import pyarrow as pa
import pyarrow.compute as pc
from pyiceberg.expressions import In
from sqlalchemy import create_engine, text

PREFIX = "sealed1:"


def engine():
    return create_engine(os.environ["ICEBERG_CATALOG_URI"], hide_parameters=True)  # errors never show the values


def sealed_fields(eng) -> dict[str, list[str]]:
    """topic -> fields to seal, e.g. {"src.ehr.patients": ["national_id"]}."""
    with eng.connect() as c:
        rows = c.execute(text("SELECT table_name, column_name FROM governance.sealed_column WHERE table_schema = 'staging'"))
        out: dict[str, list[str]] = {}
        for table, column in rows:
            schema, _, name = table.partition("_")
            out.setdefault(f"src.{schema}.{name}", []).append(column)
    return out


def seal_values(eng, values: list[str]) -> dict[str, str]:
    values = sorted({v for v in values if v is not None and not v.startswith(PREFIX)})
    if not values:
        return {}
    q = text("SELECT v, governance.seal(v) FROM unnest(CAST(:vals AS text[])) AS v")
    with eng.connect() as c:
        return dict(c.execute(q, {"vals": values}).fetchall())


def seal_rows(eng, fields: dict[str, list[str]], rows: list[dict]) -> int:
    """Seals the listed fields inside the before/after JSON of archive rows, in place. Returns rows changed."""
    todo = [r for r in rows if r["topic"] in fields]
    if not todo:
        return 0
    images = []
    for r in todo:
        for side in ("before", "after"):
            if r[side]:
                images.append((r, side, json.loads(r[side])))
    plain = [img.get(f) for r, side, img in images for f in fields[r["topic"]] if isinstance(img.get(f), str)]
    sealed = seal_values(eng, plain)
    changed = set()
    for r, side, img in images:
        hit = False
        for f in fields[r["topic"]]:
            if isinstance(img.get(f), str) and img[f] in sealed:
                img[f], hit = sealed[img[f]], True
        if hit:
            r[side] = json.dumps(img)
            changed.add(id(r))
    return len(changed)


def seal_archive():
    """One-off: seals the listed fields in every archived event, then removes the snapshots and files that held them."""
    import retention
    from lakehouse import catalog, table

    eng = engine()
    fields = sealed_fields(eng)
    tbl = table(catalog())
    flt = In("topic", list(fields))
    arrow = tbl.scan(row_filter=flt).to_arrow()
    rows = arrow.to_pylist()
    n = seal_rows(eng, fields, rows)
    print(f"sealing: {len(rows)} events on {', '.join(fields)}; {n} needed sealing", flush=True)
    if n:
        tbl.overwrite(pa.Table.from_pylist(rows, schema=arrow.schema), overwrite_filter=flt)
        left = tbl.scan(row_filter=flt).to_arrow()
        assert left.num_rows == len(rows), (left.num_rows, len(rows))
        # Earlier snapshots still point at the plain files: expire them now and delete what nothing references.
        retention.run(snapshot_age=dt.timedelta(0))
    for topic, cols in fields.items():
        part = arrow.filter(pc.equal(arrow["topic"], topic)) if n == 0 else tbl.scan(row_filter=In("topic", [topic])).to_arrow()
        plain = sum(1 for r in part.to_pylist() for side in ("before", "after") if r[side]
                    for c in cols if isinstance(json.loads(r[side]).get(c), str) and not json.loads(r[side])[c].startswith(PREFIX))
        print(f"sealing: {topic}: {plain} plain values left", flush=True)


if __name__ == "__main__":
    seal_archive()
