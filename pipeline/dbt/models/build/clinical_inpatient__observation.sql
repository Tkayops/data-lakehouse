select 'ehr:obs:' || id as observation_id, 'ehr:' || admission_no as encounter_id, loinc as loinc_code,
       value as value_num, unit, observed_at
from {{ source('ehr', 'observations') }}
