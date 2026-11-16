select po_no as po_id, line_no, item_code as product_id, qty as quantity, unit_cost
from {{ source('erp', 'po_lines') }}
