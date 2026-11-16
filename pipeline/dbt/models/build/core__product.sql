select item_code as product_id, name, category, atc as atc_code, unit, price as list_price
from {{ source('erp', 'items') }}
