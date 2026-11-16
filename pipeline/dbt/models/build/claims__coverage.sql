select c.coverage_no as coverage_id, pi.patient_id, c.payer_code as payer_org, c.plan as plan_name,
       c.member_no as member_number, c.start_date, c.end_date, c.status
from {{ source('billing', 'coverages') }} c
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = c.patient_no
