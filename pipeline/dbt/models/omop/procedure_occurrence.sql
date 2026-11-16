-- OMOP CDM 5.4 PROCEDURE_OCCURRENCE: procedures performed in eligible stays, with the hospital's own codes.
select {{ omop_id("'procedure:' || p.procedure_id") }} as procedure_occurrence_id,
       v.person_id,
       0 as procedure_concept_id,
       {{ shifted('p.performed_start', 'v.shift') }}::date as procedure_date,
       ({{ shifted('p.performed_start', 'v.shift') }} at time zone 'UTC') as procedure_datetime,
       {{ shifted('p.performed_end', 'v.shift') }}::date as procedure_end_date,
       ({{ shifted('p.performed_end', 'v.shift') }} at time zone 'UTC') as procedure_end_datetime,
       32817 as procedure_type_concept_id,
       0 as modifier_concept_id,
       1 as quantity,
       null::bigint as provider_id,
       v.visit_occurrence_id,
       null::bigint as visit_detail_id,
       p.procedure_code as procedure_source_value,
       0 as procedure_source_concept_id,
       null::varchar(50) as modifier_source_value
from {{ source('omop_inpatient', 'procedure') }} p
join {{ ref('omop_encounters') }} v on v.encounter_id = p.encounter_id
where p.performed_start is not null
