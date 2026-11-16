select w.work_order_no as work_order_id, w.asset_no as asset_id, w.kind, w.opened_at, w.closed_at, w.status, w.cost,
       w.downtime_hours
from {{ source('erp', 'work_orders') }} w
join {{ ref('operations__asset') }} a on a.asset_id = w.asset_no
