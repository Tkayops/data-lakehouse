select item_code as product_id, name, category, atc as atc_code, unit, price as list_price
from {{ source('erp', 'items') }}
union all
-- SIMBIS items, services and drugs (migration 034), keyed SMB-<itemcode>.
select product_id, name, category, atc_code, unit, list_price
from {{ source('simbis', 'products') }}
