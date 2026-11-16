select 'ehr:vdx:' || id as diagnosis_id, 'ehr:' || visit_no as encounter_id, icd10 as icd10_code, rank, recorded_at
from {{ source('ehr', 'visit_diagnoses') }}
