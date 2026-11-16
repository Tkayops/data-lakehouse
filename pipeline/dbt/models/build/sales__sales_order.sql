select order_no as order_id, customer_code as customer_id, ordered_at, channel, status, total
from {{ source('erp', 'sales_orders') }}
