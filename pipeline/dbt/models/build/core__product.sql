select item_code as product_id, name, category, atc as atc_code, unit, price as list_price
from {{ source('erp', 'items') }}
union all
-- SIMBIS items, services and drugs (migration 034), keyed SMB-<itemcode>.
-- The source category name (LABORATORY, ...) is not in the warehouse vocabulary, so the category comes from
-- the source table: master_medicine -> drug, master_services -> service, master_item -> supply (migration 044).
select product_id,
       -- some SIMBIS catalogue rows have no name; keep them (other tables may reference the code) with a placeholder
       coalesce(name, 'Unnamed item ' || substr(product_id, 5)) as name,
       case product_type when 'drug' then 'drug' when 'service' then 'service' else 'supply' end as category,
       atc_code, unit, list_price
from {{ source('simbis', 'products') }}
