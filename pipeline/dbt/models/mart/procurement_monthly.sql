-- Purchase orders, spend and supplier lead time per vendor, facility and month.
with lead as (
  select po_id, min(received_at) as first_receipt from {{ source('live_procurement', 'goods_receipt') }} group by po_id
)
select date_trunc('month', po.ordered_at)::date as month, po.vendor_id, v.name as vendor_name, po.facility_id,
       count(*) as purchase_orders,
       sum(po.total) as spend,
       round(avg(extract(epoch from (l.first_receipt - po.ordered_at)) / 86400.0)::numeric, 1) as avg_lead_time_days
from {{ source('live_procurement', 'purchase_order') }} po
join {{ source('live_core', 'vendor') }} v on v.vendor_id = po.vendor_id
left join lead l on l.po_id = po.po_id
where po.status <> 'cancelled'
group by 1, 2, 3, 4
