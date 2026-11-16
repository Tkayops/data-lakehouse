-- Medicine availability per facility and month, from the monthly stock snapshots: units on hand, whether the
-- medicine was out of stock or at or below its reorder point.
select s.as_of as month, s.facility_id, s.product_id, p.name as medicine, p.atc_code,
       s.on_hand, s.reorder_point,
       s.on_hand <= 0 as out_of_stock,
       s.on_hand <= coalesce(s.reorder_point, 0) as at_or_below_reorder_point
from {{ source('live_procurement_stock', 'stock_level') }} s
join {{ source('live_core', 'product') }} p on p.product_id = s.product_id
where p.category = 'drug'
