select d.dispense_no as dispense_id, d.prescription_no as prescription_id, d.item_code as product_id,
       d.facility_code as facility_id, d.qty as quantity, d.dispensed_at, d.status, d.unit_cost
from {{ source('erp', 'dispenses') }} d
join {{ ref('pharmacy__medication_request') }} r on r.prescription_id = d.prescription_no
