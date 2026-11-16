-- Utility use and cost per facility and month, with cost per bed for the hospitals.
select u.month, u.facility_id, u.utility, u.quantity, u.unit, u.cost,
       case when f.beds > 0 then round(u.cost / f.beds, 2) end as cost_per_bed
from {{ source('live_operations', 'utility_reading') }} u
join {{ source('live_core', 'facility') }} f on f.facility_id = u.facility_id
