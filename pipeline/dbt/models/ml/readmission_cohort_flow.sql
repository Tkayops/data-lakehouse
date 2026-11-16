-- How the readmission cohort is drawn, step by step, for the model card. Counts under 5 are suppressed.
with s as (select * from {{ ref('ml_stays') }}),
f as (select * from {{ ref('readmission_features') }}),
steps as (
  select 1 as step, 'Inpatient admissions, not cancelled' as description, count(*) as stays from s
  union all
  select 2, 'Excluded: patient refused research use (FHIR Consent)', count(*) filter (where research_refused) from s
  union all
  select 3, 'Excluded: restricted stay or patient (confidentiality or sensitivity label)',
         count(*) filter (where restricted and not research_refused) from s
  union all
  select 4, 'Excluded: still in hospital',
         count(*) filter (where not research_refused and not restricted and discharged_at is null) from s
  union all
  select 5, 'Excluded: died, or transferred to another hospital',
         count(*) filter (where not research_refused and not restricted and discharged_at is not null
                            and coalesce(discharge_disposition, '') in ('deceased', 'transferred')) from s
  union all
  select 6, 'Index stays (rows in ml.readmission_features)', count(*) from f
  union all
  select 7, 'Index stays whose 30-day label is complete', count(*) filter (where label_complete) from f
  union all
  select 8, 'Of those, readmitted within 30 days', count(*) filter (where label_complete and readmitted_30d) from f
)
select step, description, {{ suppress('stays') }} as stays
from steps
