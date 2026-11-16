select po_no as po_id, vendor_code as vendor_id, facility_code as facility_id, ordered_at, status, total
from {{ source('erp', 'purchase_orders') }}
