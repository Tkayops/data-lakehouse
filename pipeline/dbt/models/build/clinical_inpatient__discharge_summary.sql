select a.encounter_id, d.written_at, d.author as author_provider_id, d.summary, d.advice, d.follow_up_date,
       d.updated_at as source_recorded_at
from {{ source('ehr', 'discharge_summaries') }} d
join {{ ref('clinical_inpatient__admission') }} a on a.encounter_id = 'ehr:' || d.admission_no
union all
-- SIMBIS discharge summaries (migration 035).
select ds.encounter_id, ds.written_at, ds.author_provider_id, ds.summary, ds.advice, ds.follow_up_date,
       ds.source_recorded_at
from {{ source('simbis', 'discharge_summaries') }} ds
