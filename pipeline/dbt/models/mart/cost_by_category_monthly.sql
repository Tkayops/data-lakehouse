-- What care costs, by category: consultations, tests, stays, operations, medicines and the rest, per facility,
-- care setting and month. Groups of fewer than 5 encounters are suppressed, amounts included.
with c as (
  select date_trunc('month', ci.service_date)::date as month, ci.facility_id,
         case e.encounter_class when 'IMP' then 'inpatient' when 'AMB' then 'outpatient' else 'other' end as care_setting,
         ci.category, ci.encounter_id, ci.amount
  from {{ source('live_finance', 'charge_item') }} ci
  left join {{ source('live_core', 'encounter') }} e on e.encounter_id = ci.encounter_id
)
select month, facility_id, care_setting, category,
       {{ suppress('count(distinct encounter_id)') }} as encounters,
       case when count(distinct encounter_id) >= 5 then round(sum(amount), 2) end as total_amount,
       case when count(distinct encounter_id) >= 5 then round(sum(amount) / count(distinct encounter_id), 2) end as avg_per_encounter
from c
group by month, facility_id, care_setting, category
