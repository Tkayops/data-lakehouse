select i.invoice_no as invoice_id, pi.patient_id, i.customer_code as customer_id,
       case when i.encounter_ref is not null then 'ehr:' || i.encounter_ref end as encounter_id,
       i.claim_no as claim_id, i.facility_code as facility_id, i.issued_at, i.due_at, i.total, i.currency::char(3) as currency, i.status
from {{ source('billing', 'invoices') }} i
left join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = i.patient_no
union all
-- SIMBIS billing headers (migration 038). A bill whose patient code is not in the identity register has neither a
-- patient nor a customer, which the table forbids: it is held back (045, build.simbis__held_back).
select iv.invoice_id, pi.patient_id, iv.customer_id, iv.encounter_id, iv.claim_id, iv.facility_id, iv.issued_at,
       iv.due_at, iv.total, iv.currency, iv.status
from {{ source('simbis', 'invoices') }} iv
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'simbis' and pi.source_patient_id = iv.patientcode
