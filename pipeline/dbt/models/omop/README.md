# OMOP research model (phase 3)

A de-identified copy of the warehouse in the [OMOP Common Data Model 5.4](https://ohdsi.github.io/CommonDataModel/cdm54.html),
the shape most research tools (OHDSI ATLAS, HADES, Achilles) read. Schema `omop`, built with the ML zone
(`dbt build --selector ml`, run by Airflow after every publish) and read by data scientists as `hdw_ml`.

| Table | From |
|---|---|
| `person` | Patients; year and month of birth only |
| `visit_occurrence` | Finished hospital stays (9201, or 262 through the emergency department) and attended clinic visits (9202) |
| `condition_occurrence` | Inpatient and outpatient diagnoses (ICD-10) |
| `procedure_occurrence` | Procedures in stays (the hospital's own codes) |
| `drug_exposure` | Completed prescriptions (ATC codes) |
| `measurement` | Lab results and vital signs (LOINC) |
| `observation_period` | First to last event per person |
| `care_site`, `cdm_source` | Facilities; what this database is |

## De-identification

The same rules as the ML zone, tested on every build (`tests/omop`):

- **No identifiers:** `person_source_value` is the research ID; OMOP IDs are hashes, and visit IDs come from the keyed stay key.
- **Dates shifted per patient:** every date of one patient moves by the same number of days, between -183 and +183,
  from a keyed hash (`governance.date_shift_days`). Intervals and ages stay true; real dates are hidden.
  Anyone aged 90 or over is reported as born 90 years ago.
- **Left out:** patients who refused research use, anything with a confidentiality or sensitivity label, sensitive
  diagnosis codes (`ml_sensitive_icd10`), and all free text (there is no `note` table).

## Vocabularies

Schema `vocab` holds the OMOP standardised vocabularies (migration 019), empty until loaded. To load them:

1. At [Athena](https://athena.ohdsi.org) (free account) choose at least ICD10, LOINC, ATC, UCUM, SNOMED and RxNorm,
   download the bundle and unzip it.
2. `scripts/load-omop-vocab.sh /path/to/folder` (each table is replaced in one transaction).
3. `docker compose --profile core --profile tools run --rm dbt build --selector ml`

Then `condition_concept_id` is the standard concept an ICD-10 code maps to ('Maps to'), `measurement_concept_id` and
`unit_concept_id` the LOINC and UCUM concepts, the `*_source_concept_id` columns the source codes' own concepts, and
`cdm_source.vocabulary_version` the release. Test `omop_concepts_are_standard` checks every filled concept is a valid
standard one. Tested on 17 Nov 2026 with local test concepts (IDs above 2,000,000,000), then removed.

Still 0 after loading: `drug_concept_id` (ATC codes are classes; drugs need RxNorm mapping by ingredient and
strength), and procedures (the hospital's own codes). Race, ethnicity and providers are not recorded. While no
vocabulary is loaded, every clinical `*_concept_id` is 0 and the code stays in `*_source_value`.
