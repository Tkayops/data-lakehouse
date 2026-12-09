# Lineage: tables, rows and columns in vs out (branch `lineage-in-vs-out`, migration 051)

Every dbt run records, from dbt's own graph, which source tables feed which output table, how many rows each holds,
and each relation's columns. It keeps every run, so the pipeline's shape can be compared over time.
Names and counts only; no row contents. Superset dashboard **Data Lineage: In vs Out** (Admin only).

| View (mart) | Shows |
|---|---|
| `lineage_tables` | each source -> output link: rows in, rows out, rows live, difference |
| `lineage_tables_by_output` | per output table: inputs, rows in (sum), rows out, difference |
| `lineage_columns` | per output table: columns carried (same name), new/derived/renamed, or left in the source |
| `lineage_column_summary` | counts of the above per table |
| `lineage_changes` | what changed since the previous run: links, row counts, columns added or removed |
| `lineage_history` | one row per run |

Limits: the row difference is approximate where an output reads several sources or joins to lookups; columns are matched
by name, so a rename shows as one "source only" and one "output only" column. For why rows are missing, see
`held_back.summary` (`pipeline/held_back/README.md`).

```sql
select * from mart.lineage_tables_by_output order by difference desc;
select * from mart.lineage_changes order by change_type, item;
```

## Revert
- Stop recording only: run dbt with `--vars '{record_lineage: false}'`.
- Remove it: `db/rollback/051_lineage_down.sql`, then `git checkout audit-and-validation`.
- The change is entirely in migration 051, the `record_lineage` macro in `pipeline/dbt/macros/record_run.sql`, one hook line in
  `dbt_project.yml`, and the `lineage` entries in `bi/superset/dashboards.py`.
- Recording is wrapped so a failure only logs a warning and never fails or blocks a dbt run or a publish.
