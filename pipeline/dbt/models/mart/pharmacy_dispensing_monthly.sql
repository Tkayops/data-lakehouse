-- Prescriptions and dispensing per facility, medicine and month: how many were filled, part-filled or not filled
-- because the medicine was out of stock. Labelled prescriptions (antiretrovirals, antidepressants) are left out.
-- Groups of fewer than 5 prescriptions are suppressed.
with r as (
  select date_trunc('month', q.prescribed_at)::date as month, q.facility_id, q.product_id, p.name as medicine, p.atc_code,
         q.prescription_id, d.status as dispense_status, d.quantity * d.unit_cost as value
  from {{ source('live_pharmacy', 'medication_request') }} q
  join {{ source('live_core', 'product') }} p on p.product_id = q.product_id
  left join {{ source('live_pharmacy', 'medication_dispense') }} d on d.prescription_id = q.prescription_id
  where q.status = 'completed' and cardinality(q.sensitivity) = 0
)
select month, facility_id, product_id, medicine, atc_code,
       {{ suppress('count(*)') }} as prescriptions,
       {{ suppress("count(*) filter (where dispense_status = 'completed')") }} as dispensed,
       {{ suppress("count(*) filter (where dispense_status = 'partial')") }} as part_dispensed,
       {{ suppress("count(*) filter (where dispense_status = 'not_dispensed')") }} as not_dispensed,
       case when count(*) >= 5 then round(100.0 * count(*) filter (where dispense_status = 'completed') / count(*), 1) end as fill_rate_pct,
       case when count(*) >= 5 then round(sum(value)::numeric, 2) end as dispensed_value
from r
group by month, facility_id, product_id, medicine, atc_code
