-- The asset register at a glance: assets by facility and type, their status, overdue servicing, and the last
-- 12 months of maintenance cost and downtime.
with wo as (
  select asset_id, sum(cost) as cost_12m, sum(downtime_hours) filter (where kind = 'corrective') as downtime_12m,
         count(*) filter (where kind = 'corrective') as repairs_12m
  from {{ source('live_operations', 'maintenance_work_order') }}
  where opened_at >= now() - interval '12 months'
  group by asset_id
)
select a.facility_id, a.asset_class, a.device_type,
       count(*) as assets,
       count(*) filter (where a.status = 'in_service') as in_service,
       count(*) filter (where a.status = 'under_repair') as under_repair,
       count(*) filter (where a.status = 'retired') as retired,
       count(*) filter (where a.status <> 'retired' and a.next_service_due < current_date) as overdue_for_service,
       coalesce(sum(wo.repairs_12m), 0) as repairs_last_12_months,
       round(coalesce(sum(wo.downtime_12m), 0)::numeric, 1) as downtime_hours_last_12_months,
       round(coalesce(sum(wo.cost_12m), 0)::numeric, 2) as maintenance_cost_last_12_months
from {{ source('live_operations', 'asset') }} a
left join wo on wo.asset_id = a.asset_id
group by a.facility_id, a.asset_class, a.device_type
