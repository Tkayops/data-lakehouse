select i.invoice_no as invoice_id, pi.patient_id, i.customer_code as customer_id,
       case when i.encounter_ref is not null then 'ehr:' || i.encounter_ref end as encounter_id,
       i.claim_no as claim_id, i.facility_code as facility_id, i.issued_at, i.due_at, i.total, i.currency::char(3) as currency, i.status
from {{ source('billing', 'invoices') }} i
left join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = i.patient_no
