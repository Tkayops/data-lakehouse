-- OMOP CDM 5.4 OBSERVATION_PERIOD: one span per person, from their first to their last recorded event.
with events as (
  select person_id, visit_start_date as d0, visit_end_date as d1 from {{ ref('visit_occurrence') }}
  union all select person_id, drug_exposure_start_date, drug_exposure_end_date from {{ ref('drug_exposure') }}
  union all select person_id, measurement_date, measurement_date from {{ ref('measurement') }}
  union all select person_id, condition_start_date, condition_start_date from {{ ref('condition_occurrence') }}
  union all select person_id, procedure_date, coalesce(procedure_end_date, procedure_date) from {{ ref('procedure_occurrence') }}
)
select {{ omop_id("'period:' || person_id::text") }} as observation_period_id,
       person_id,
       min(d0) as observation_period_start_date,
       max(greatest(d0, d1)) as observation_period_end_date,
       32817 as period_type_concept_id
from events
group by person_id
