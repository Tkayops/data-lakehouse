select 'ehr:obs:' || id as observation_id, 'ehr:' || admission_no as encounter_id, loinc as loinc_code,
       value as value_num, unit, observed_at
from {{ source('ehr', 'observations') }}
union all
-- SIMBIS inpatient vitals (migration 035).
select observation_id, encounter_id, loinc_code, value_num, unit, observed_at
from {{ source('simbis', 'observations') }}
