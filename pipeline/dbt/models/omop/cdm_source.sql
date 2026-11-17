-- OMOP CDM 5.4 CDM_SOURCE: what this database is, and which vocabulary release is loaded (none: concept_ids are 0
-- and the source code is kept in the *_source_value columns; see models/omop/README.md).
select 'Data Lakehouse research model'::varchar(255) as cdm_source_name,
       'HDW-OMOP'::varchar(25) as cdm_source_abbreviation,
       'Data Lakehouse'::varchar(255) as cdm_holder,
       'De-identified copy of the warehouse: research IDs, per-patient date shift, no free text, no patients who refused research, nothing labelled or restricted, no sensitive codes.'::text as source_description,
       null::varchar(255) as source_documentation_reference,
       'pipeline/dbt/models/omop'::varchar(255) as cdm_etl_reference,
       current_date as source_release_date,
       current_date as cdm_release_date,
       'v5.4'::varchar(10) as cdm_version,
       0 as cdm_version_concept_id,
       coalesce((select left(vocabulary_version, 20) from {{ source('omop_vocab', 'vocabulary') }}
                  where vocabulary_id = 'None'), 'none loaded')::varchar(20) as vocabulary_version
