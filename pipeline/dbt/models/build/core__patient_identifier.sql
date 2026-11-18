-- Patient index: every source identity, mapped to one enterprise patient ID.
select 'ehr'::text as source_system, patient_no as source_patient_id,
       {{ enterprise_id(opened('national_id'), "'ehr'", 'patient_no') }} as patient_id
from {{ source('ehr', 'patients') }}
