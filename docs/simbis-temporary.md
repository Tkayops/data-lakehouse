# SIMBIS dump in live/mart — temporary, behind one switch

SIMBIS is an HMIS used by a chain of ~64 locations (`LTC-1` … `LTC-64`). Its dump is published into `live` and
`mart` **temporarily**. Every other source keeps strict validation, and no table rule was loosened: SIMBIS rows are
mapped to meet the rules, and rows that cannot meet them are held back and counted, never guessed.

To undo it: **"revert to original"** = `scripts/simbis-temp.sh revert`.

## Why it was needed

A publish dry run on the server (5 Dec 2026) showed 10 of 53 tables rejected by the live tables' own rules. A fuller
check (`scripts/publish-check.sql`, which lists every failing rule, not just the first per table) found 5 more behind
them. All were SIMBIS mapping gaps:

| Gap | What the build does now |
|---|---|
| ~109 visits with a blank `location_code` | the branch named in the department → the code most visits of that branch use, else the location of that name, else placeholder `SMB-UNKNOWN` |
| every patient's home facility `SIMBIS-MAIN` (032 assumed one hospital) | the location the patient visited most; none without visits |
| visit status `completed` / `Completed` / empty | `finished` / `finished` / `arrived` |
| lab/radiology orders: no facility, no priority | the visit's facility; `routine`; status `completed` (or `cancelled`) |
| radiology reports: no section, status `completed` | `imaging`; `final` |
| test codes not in the test list (the SIMBIS catalogue is empty on the server) | tests added from the item names in the result rows (`laboratory` / `imaging`) |
| lab results: no interpretation | worked out: H / L / N from the reference range, POS / NEG from the text; otherwise **held back** |
| medications: no route | `unspecified` |
| bills whose patient code is not in the identity register | **held back** |
| visits whose doctor code is not in the SIMBIS doctor list (7,894 on the server) | kept, doctor left blank |
| outpatient diagnoses whose visit did not come through (7) | **held back** |
| orders with no item code (2) | **held back** |
| drugs with no dose form (79) | `unspecified` |

`select * from build.simbis__held_back;` after a build lists what was held back, with example keys.

The data-quality tests these fixes satisfy are back to hard failures (they had been downgraded to warnings):
patient home facility, encounter/visit/service-request facility, visit status, lab interpretation.

## What changed

* `db/migrations/045_simbis_temporary_publish.sql`: the switch (`governance.simbis_switch`,
  `governance.simbis_enabled()`), copies of the original and the new staging view definitions, the branch → location
  view, and the three corrected staging views (`simbis_visits`, `simbis_lab_results`, `simbis_medications`). No table
  changes.
* `pipeline/dbt/macros/simbis_switch.sql`: every `source('simbis', …)` reads as empty while the switch is off.
* Build models: `core__patient`, `core__facility`, `diagnostics__service_request`, `diagnostics__diagnostic_report`,
  `diagnostics__test_definition`, `diagnostics__lab_result`, `finance__invoice`, new `simbis__held_back`.
* `scripts/simbis-temp.sh` (`status` / `on` / `off` / `revert`), `scripts/publish-check.sql` (read-only).

## On the server

Run from `~/health-dw`, the same way as `scripts/simbis-pipeline.sh`.

1. **Back up first:** run the backup job, so the current `live` and `mart` can be restored if anything goes wrong.
2. **Get the branch:** `git fetch && git checkout fix/simbis-temp-publish`. It is based on `deploy-fixes`.
3. **Apply migration 045:** `docker compose --profile core run --rm migrate`. The switch starts **on**.
4. **Rebuild:** `scripts/simbis-pipeline.sh start --dbt-only`, then follow it with `scripts/simbis-pipeline.sh status`.
5. **If the build reports `PUBLISH SKIPPED`, or before publishing at all**, list every failing rule:
   `docker compose exec -T warehouse psql -U postgres -d hdw -X -f - < scripts/publish-check.sql`.
   The last line must say `== 0 rule(s) would fail`.
6. **Check the result:** `scripts/simbis-temp.sh status` shows the switch, the SIMBIS rows in `live`, and what was held
   back. Then open the Superset dashboards.

## Revert to original

```
scripts/simbis-temp.sh revert
```

This does four things:
* switches SIMBIS off;
* puts the three staging views back exactly as they were before 045 (saved in `governance.simbis_original_views`);
* rebuilds, which removes every SIMBIS row from `live` and `mart`;
* `status` should then show 0 encounters.

`scripts/simbis-temp.sh on` puts the 045 views back and switches SIMBIS on again.

The staging copies of the dump and the identity register (`mpi`) keep their SIMBIS rows: they are never published.
Removing them, or the code itself (`git revert` of this branch), is a separate decision.

## Tested

On a laptop, against fictional SIMBIS rows that reproduce each gap:
* migrate on an empty database;
* build with the switch on: 404 nodes pass, all 53 tables publish, `publish-check` shows 0 failing;
* revert and build: no SIMBIS rows in `live` or `mart`, views back to the originals;
* on and build: SIMBIS rows back, 0 failing.

**Not yet run against the full dump.** On the server, step 5 is the check that matters.

## Pipeline and Validation dashboard (migration 046)

Every dbt run now records, before publishing, one row per validation rule (dbt test) with its result and failing-row count
(`audit.validation_result`), the rows each table built and what is live (`audit.table_count`), and the SIMBIS held-back
counts. Superset shows them as **Pipeline and Validation** (`/superset/dashboard/hdw-pipeline/`, Admin only) from four
`mart.pipeline_*` views: rules passed / failed / warned, results per run, every rule and its status, rows in per table,
and what was held back. The dashboard fills after the next `dbt build`; on the server run
`scripts/realdata.sh --profile core run --rm migrate`, then re-run the pipeline, then restart Superset (it rebuilds dashboards on start).
