select order_no as order_id, line_no, item_code as product_id, qty as quantity, unit_price
from {{ source('erp', 'sales_order_lines') }}
