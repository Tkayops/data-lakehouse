select 'ehr:dx:' || id as diagnosis_id, 'ehr:' || admission_no as encounter_id, icd10 as icd10_code, rank, recorded_at
from {{ source('ehr', 'admission_diagnoses') }}
union all
-- SIMBIS inpatient diagnoses (migration 035).
select diagnosis_id, encounter_id, icd10_code, rank, recorded_at
from {{ source('simbis', 'admission_diagnoses') }}
