-- Source code -> OMOP concepts, through the standardised vocabularies in schema `vocab` (scripts/load-omop-vocab.sh).
-- Empty while none is loaded, so every concept_id stays 0. One row per (family, code); for ICD-10 the WHO ICD10 wins
-- over ICD10CM. standard_concept_id is the code itself when it is standard (LOINC, UCUM), else its 'Maps to' target.
-- ATC codes are classes, not drugs, so they have no standard drug concept: drug_concept_id stays 0 for them.
{{ config(materialized='ephemeral') }}

select distinct on (family, concept_code) family, concept_code, source_concept_id, standard_concept_id
from (
  select case when c.vocabulary_id in ('ICD10', 'ICD10CM') then 'ICD10' else c.vocabulary_id end as family,
         c.vocabulary_id, c.concept_code, c.concept_id as source_concept_id,
         coalesce(case when c.standard_concept = 'S' then c.concept_id end,
                  (select min(cr.concept_id_2)
                     from {{ source('omop_vocab', 'concept_relationship') }} cr
                     join {{ source('omop_vocab', 'concept') }} t on t.concept_id = cr.concept_id_2
                    where cr.concept_id_1 = c.concept_id and cr.relationship_id = 'Maps to' and cr.invalid_reason is null
                      and t.standard_concept = 'S' and t.invalid_reason is null), 0) as standard_concept_id
  from {{ source('omop_vocab', 'concept') }} c
  where c.vocabulary_id in ('ICD10', 'ICD10CM', 'LOINC', 'ATC', 'UCUM') and c.invalid_reason is null
) x
order by family, concept_code, vocabulary_id
