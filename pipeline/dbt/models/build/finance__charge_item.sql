-- FHIR ChargeItem: each patient invoice broken down by what the money was for.
select ch.charge_no as charge_id, ch.invoice_no as invoice_id, ch.line_no, i.patient_id, i.encounter_id, i.facility_id,
       ch.service_date, ch.category, ch.item_code as product_id, ch.description,
       ch.qty as quantity, ch.unit_price, ch.amount
from {{ source('billing', 'charges') }} ch
join {{ ref('finance__invoice') }} i on i.invoice_id = ch.invoice_no
