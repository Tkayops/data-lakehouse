-- One row per eligible inpatient discharge (the index stay): what was known at discharge, and whether the
-- patient was readmitted within 30 days.
-- De-identified: stay keys and research IDs instead of encounter and patient IDs, ages top-coded at 90,
-- dates reduced to the discharge month, and sensitive diagnosis codes (var ml_sensitive_icd10) left out.
-- Point in time: every feature uses only data recorded by the moment of discharge.
-- Restricted stays are invisible here, as features and as readmissions; see readmission_cohort_flow.
-- The features themselves are macros/readmission.sql, shared with serving (models/serving).
with eligible as (
  select * from {{ ref('ml_stays') }} where not research_refused and not restricted
),
watermark as (
  -- A label is complete once 30 days of later admissions have arrived. Measure that against the newest
  -- admission the warehouse holds, not the clock, so a stalled pipeline never marks labels complete early.
  select max(admitted_at) as data_as_of from {{ ref('ml_stays') }}
),
idx as (
  select * from eligible
  where discharged_at is not null
    and coalesce(discharge_disposition, '') not in ('deceased', 'transferred')
),
{{ readmission_feature_ctes('idx', 'eligible', 'ml') }}
select governance.stay_key(i.encounter_id) as stay_key,
       i.research_id,
       i.facility_id,
       date_trunc('month', i.discharged_at)::date as discharge_month,
{{ readmission_feature_columns() }},
       exists (select 1 from eligible n
                where n.patient_id = i.patient_id and n.encounter_id <> i.encounter_id
                  and n.admitted_at > i.discharged_at and n.admitted_at <= i.discharged_at + interval '30 days') as readmitted_30d,
       i.discharged_at + interval '30 days' <= w.data_as_of as label_complete,
       now() as built_at
from idx i
cross join watermark w
{{ readmission_feature_joins() }}