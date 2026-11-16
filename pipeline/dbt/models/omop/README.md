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

## Not mapped yet

No standard vocabulary is loaded, so every clinical `*_concept_id` is `0` and the code is kept in `*_source_value`
(ICD-10, LOINC, ATC, local procedure codes). Gender, visit and type concepts are standard. To map the rest, download
the vocabularies (ICD10, LOINC, ATC, RxNorm, SNOMED) from [Athena](https://athena.ohdsi.org) into a `vocab` schema
and join on `concept_code`. Race, ethnicity and providers are not recorded.
