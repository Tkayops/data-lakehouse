select 'ehr:vdx:' || id as diagnosis_id, 'ehr:' || visit_no as encounter_id, icd10 as icd10_code, rank, recorded_at
from {{ source('ehr', 'visit_diagnoses') }}
union all
-- SIMBIS outpatient diagnoses (migration 035).
-- A diagnosis whose visit did not come through is held back (045, build.simbis__held_back).
select d.diagnosis_id, d.encounter_id, d.icd10_code, d.rank, d.recorded_at
from {{ source('simbis', 'visit_diagnoses') }} d
join {{ ref('clinical_outpatient__visit') }} v on v.encounter_id = d.encounter_id
