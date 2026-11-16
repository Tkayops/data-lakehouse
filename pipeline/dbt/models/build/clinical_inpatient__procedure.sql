select p.procedure_no as procedure_id, a.encounter_id, a.patient_id, a.facility_id, p.procedure_code, p.procedure_name,
       p.procedure_type, p.performed_start, p.performed_end, p.surgeon as surgeon_provider_id, p.theatre, p.anaesthesia,
       p.outcome, p.updated_at as source_recorded_at
from {{ source('ehr', 'procedures') }} p
join {{ ref('clinical_inpatient__admission') }} a on a.encounter_id = 'ehr:' || p.admission_no
