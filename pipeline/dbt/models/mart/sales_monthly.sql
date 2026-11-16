-- Orders, units and revenue per channel, product category and month (fulfilled orders only).
select date_trunc('month', o.ordered_at)::date as month, o.channel, p.category as product_category,
       count(distinct o.order_id) as orders,
       sum(l.quantity) as units,
       sum(l.quantity * l.unit_price) as revenue
from {{ source('live_sales', 'sales_order') }} o
join {{ source('live_sales', 'order_line') }} l on l.order_id = o.order_id
join {{ source('live_core', 'product') }} p on p.product_id = l.product_id
where o.status = 'fulfilled'
group by 1, 2, 3
