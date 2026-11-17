-- OMOP CDM 5.4 MEASUREMENT: lab results (LOINC) and vital signs (LOINC). Tests with a sensitivity tag or label,
-- a sensitive reason, or from an encounter the model may not use are left out.
with enc as materialized (select * from {{ ref('omop_encounters') }}),
map as materialized (select * from {{ ref('omop_concept_map') }} where family in ('LOINC', 'UCUM')),
lab as (
  select 'lab:' || r.result_id as source_key, e.person_id, e.shift, v.visit_occurrence_id,
         r.resulted_at as measured_at, r.test_code, r.value_num, r.unit, r.ref_low, r.ref_high,
         coalesce(r.value_text, r.interpretation) as value_source_value
  from {{ source('omop_diagnostics', 'lab_result') }} r
  join {{ source('omop_diagnostics', 'service_request') }} s on s.order_id = r.order_id
  join {{ source('omop_diagnostics', 'test_definition') }} t on t.test_code = r.test_code
  join {{ ref('omop_patients') }} e on e.patient_id = s.patient_id
  left join enc v on v.encounter_id = s.encounter_id
  where t.sensitive_tag is null
    and s.confidentiality = 'N' and cardinality(s.sensitivity) = 0
    and coalesce(s.reason_icd10, '') !~ '{{ var("ml_sensitive_icd10") }}'
    and (s.encounter_id is null or v.visit_occurrence_id is not null)
    and r.resulted_at is not null
),
vital as (
  select 'vital:' || o.observation_id, v.person_id, v.shift, v.visit_occurrence_id,
         o.observed_at, o.loinc_code, o.value_num, o.unit, null::numeric, null::numeric, null::text
  from {{ source('omop_inpatient', 'observation') }} o
  join enc v on v.encounter_id = o.encounter_id
)
select {{ omop_id("m.source_key") }} as measurement_id,
       m.person_id,
       coalesce(l.standard_concept_id, 0) as measurement_concept_id,
       {{ shifted('m.measured_at', 'm.shift') }}::date as measurement_date,
       ({{ shifted('m.measured_at', 'm.shift') }} at time zone 'UTC') as measurement_datetime,
       null::varchar(10) as measurement_time,
       32817 as measurement_type_concept_id,
       null::integer as operator_concept_id,
       m.value_num as value_as_number,
       null::integer as value_as_concept_id,
       coalesce(u.standard_concept_id, 0) as unit_concept_id,
       m.ref_low as range_low,
       m.ref_high as range_high,
       null::bigint as provider_id,
       m.visit_occurrence_id,
       null::bigint as visit_detail_id,
       m.test_code as measurement_source_value,
       coalesce(l.source_concept_id, 0) as measurement_source_concept_id,
       m.unit as unit_source_value,
       u.source_concept_id as unit_source_concept_id,
       m.value_source_value,
       null::bigint as measurement_event_id,
       null::integer as meas_event_field_concept_id
from (select * from lab union all select * from vital) m
left join map l on l.family = 'LOINC' and l.concept_code = m.test_code
left join map u on u.family = 'UCUM' and u.concept_code = m.unit
