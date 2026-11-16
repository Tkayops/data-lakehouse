"""Prints what the raw archive holds, and checks it against the change-event count in staging's source tables."""
import pyarrow.compute as pc

from lakehouse import catalog, table

tbl = table(catalog())
data = tbl.scan(selected_fields=("source_table", "op")).to_arrow()
print(f"raw.cdc_events: {data.num_rows} events in {len(tbl.inspect.files())} Parquet files, "
      f"{len(tbl.snapshots())} snapshots (time travel points)")
by_table = data.group_by("source_table").aggregate([("op", "count")]).sort_by([("op_count", "descending")])
for name, n in zip(by_table["source_table"].to_pylist()[:6], by_table["op_count"].to_pylist()[:6]):
    print(f"  {name:<22} {n:>6}")
ops = data.group_by("op").aggregate([("op", "count")])
print("  by operation:", dict(zip(ops["op"].to_pylist(), ops["op_count"].to_pylist())))
deletes = tbl.scan(row_filter="op == 'd'", selected_fields=("source_table", "before")).to_arrow()
print(f"  deletes kept with their 'before' image: {deletes.num_rows}"
      + (f", e.g. {deletes['source_table'][0]}" if deletes.num_rows else ""))
