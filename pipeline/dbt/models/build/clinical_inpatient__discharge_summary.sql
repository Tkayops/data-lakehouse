select a.encounter_id, d.written_at, d.author as author_provider_id, d.summary, d.advice, d.follow_up_date,
       d.updated_at as source_recorded_at
from {{ source('ehr', 'discharge_summaries') }} d
join {{ ref('clinical_inpatient__admission') }} a on a.encounter_id = 'ehr:' || d.admission_no
