select 'ehr:vdx:' || id as diagnosis_id, 'ehr:' || visit_no as encounter_id, icd10 as icd10_code, rank, recorded_at
from {{ source('ehr', 'visit_diagnoses') }}
union all
-- SIMBIS outpatient diagnoses (migration 035).
select diagnosis_id, encounter_id, icd10_code, rank, recorded_at
from {{ source('simbis', 'visit_diagnoses') }}
