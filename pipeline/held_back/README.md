# Held back: what the SIMBIS build leaves out, and where to change it

Everything the build holds back, or keeps with a placeholder, is listed in the database schema `held_back`
(migration 048). It is views over staging only: nothing is copied, and the data stays where it was. **Owner-only**:
the views show row-level records and patient codes, so the API, Superset and the ML zone cannot read them.

```sh
docker exec -it hdw-warehouse-1 psql -U postgres -d hdw
```

```sql
select * from held_back.summary order by source_rows desc;            -- what, why, how many, which view lists the rows
select * from held_back.lab_result_text_values limit 50;              -- unique held-back lab text values and counts
select * from held_back.lab_result_numeric_no_range limit 50;         -- held-back numbers by test and unit
select * from held_back.lab_result limit 20;                          -- sample rows, with the reason
```

| Reason | View with the rows | Where the rule is | How to change it |
|---|---|---|---|
| Lab result, text not in the word list | `held_back.lab_result` (reason: text value...) | `db/migrations/045_simbis_temporary_publish.sql`, view `staging.simbis_lab_results` (the `POS`/`NEG` word lists) | add the words from `lab_result_text_values` to the lists |
| Lab result, number with no reference range | `held_back.lab_result_numeric_no_range` | same view (`L`/`H`/`N` need `ref_low`/`ref_high`) | load reference ranges per test, or accept numbers without a range as interpretation `N` |
| Lab result, no value | `held_back.lab_result` | `pipeline/dbt/models/build/diagnostics__lab_result.sql` (`where lr.interpretation is not null`) | decide a default interpretation |
| Bill, patient not in identity register | `held_back.invoice_no_patient` | `finance__invoice.sql` (inner join to `core__patient_identifier`) | fix the identity load, or change the join |
| Order, visit is not an encounter | `held_back.order_held` | `diagnostics__service_request.sql` (join to `core__encounter`) | fix the visit rule, or give orders a facility another way |
| Order with no item code | `held_back.order_held` | `diagnostics__service_request.sql` (`where o.test_code is not null`) | map a default test |
| Diagnosis, visit did not come through | `held_back.diagnosis_no_visit` | `clinical_outpatient__diagnosis.sql` (join to the visit) | fix the visit rule |
| Doctor blank (kept) / `SMB-UNKNOWN` (kept) | `held_back.visit_kept_with_gap` | `clinical_outpatient__visit.sql`, `core__facility.sql`, migration 045 | add the doctor or location mapping |
| Patient code not in identity register, other tables | `held_back.no_patient_register` | the SIMBIS branch of each model (inner join to `core__patient_identifier`) | fix the identity load |

`build.simbis__held_back` and `mart.pipeline_held_back` hold the counts per run; these views hold the rows.
To remove the schema: `DROP SCHEMA held_back CASCADE;` (the rollback script does it).
