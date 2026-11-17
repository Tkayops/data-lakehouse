-- OMOP CDM 5.4 CONDITION_OCCURRENCE: diagnoses recorded in stays and clinic visits, as ICD-10 source codes.
-- Sensitive codes (var ml_sensitive_icd10) are left out, as in the ML zone. Concepts come from the vocabularies when
-- they are loaded (omop_concept_map), else 0.
with map as materialized (select * from {{ ref('omop_concept_map') }} where family = 'ICD10'),
d as (
  select diagnosis_id, encounter_id, icd10_code, rank, recorded_at from {{ source('omop_inpatient', 'diagnosis') }}
  union all
  select diagnosis_id, encounter_id, icd10_code, rank, recorded_at from {{ source('omop_outpatient', 'diagnosis') }}
)
select {{ omop_id("'condition:' || d.diagnosis_id") }} as condition_occurrence_id,
       v.person_id,
       coalesce(m.standard_concept_id, 0) as condition_concept_id,
       {{ shifted('coalesce(d.recorded_at, v.start_at)', 'v.shift') }}::date as condition_start_date,
       ({{ shifted('coalesce(d.recorded_at, v.start_at)', 'v.shift') }} at time zone 'UTC') as condition_start_datetime,
       null::date as condition_end_date,
       null::timestamp as condition_end_datetime,
       32817 as condition_type_concept_id,
       0 as condition_status_concept_id,
       null::varchar(20) as stop_reason,
       null::bigint as provider_id,
       v.visit_occurrence_id,
       null::bigint as visit_detail_id,
       d.icd10_code as condition_source_value,
       coalesce(m.source_concept_id, 0) as condition_source_concept_id,
       case when d.rank = 1 then 'primary' else 'secondary' end as condition_status_source_value
from d
join {{ ref('omop_encounters') }} v on v.encounter_id = d.encounter_id
left join map m on m.concept_code = d.icd10_code
where d.icd10_code !~ '{{ var("ml_sensitive_icd10") }}'
