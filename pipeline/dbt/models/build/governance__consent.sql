select c.consent_no as consent_id, pi.patient_id, c.status, c.decision as provision_type,
       {{ tag_array('c.purposes') }} as purposes, {{ tag_array('c.actors') }} as actors,
       c.start_date as period_start, c.end_date as period_end, c.recorded_at, 'ehr'::text as source_system
from {{ source('ehr', 'consents') }} c
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = c.patient_no
