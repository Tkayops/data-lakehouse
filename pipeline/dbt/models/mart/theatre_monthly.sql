-- Operating theatre use per theatre and month: bookings, cancellations and postponements, hours operating.
-- Groups of fewer than 5 bookings are suppressed.
with b as (
  select date_trunc('month', b.scheduled_start)::date as month, b.facility_id, b.theatre, b.status,
         extract(epoch from p.performed_end - p.performed_start) / 3600.0 as hours
  from {{ source('live_inpatient', 'theatre_booking') }} b
  left join {{ source('live_inpatient', 'procedure') }} p on p.procedure_id = b.procedure_id
)
select month, facility_id, theatre,
       {{ suppress('count(*)') }} as bookings,
       {{ suppress("count(*) filter (where status = 'completed')") }} as completed,
       {{ suppress("count(*) filter (where status in ('cancelled', 'postponed'))") }} as cancelled_or_postponed,
       case when count(*) >= 5 then round(100.0 * count(*) filter (where status in ('cancelled', 'postponed')) / count(*), 1) end
         as cancellation_rate_pct,
       case when count(*) >= 5 then round(sum(hours)::numeric, 1) end as hours_operating
from b
group by month, facility_id, theatre
