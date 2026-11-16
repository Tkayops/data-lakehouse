select facility_code as facility_id, item_code as product_id, as_of, on_hand, reorder_point
from {{ source('erp', 'stock_levels') }}
