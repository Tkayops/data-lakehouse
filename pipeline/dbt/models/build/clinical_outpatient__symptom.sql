select 'ehr:' || s.id as symptom_id, v.encounter_id, s.symptom_code, s.recorded_at
from {{ source('ehr', 'visit_symptoms') }} s
join {{ ref('clinical_outpatient__visit') }} v on v.encounter_id = 'ehr:' || s.visit_no
