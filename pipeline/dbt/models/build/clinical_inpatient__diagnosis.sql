select 'ehr:dx:' || id as diagnosis_id, 'ehr:' || admission_no as encounter_id, icd10 as icd10_code, rank, recorded_at
from {{ source('ehr', 'admission_diagnoses') }}
