select grn_no as receipt_id, po_no as po_id, received_at, complete as is_complete
from {{ source('erp', 'goods_receipts') }}
