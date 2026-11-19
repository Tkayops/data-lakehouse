select i.item_code as product_id, i.dose_form, i.route
from {{ source('erp', 'items') }} i
where i.category = 'drug' and i.dose_form is not null
union all
-- SIMBIS drug products (migration 037).
select product_id, dose_form, route
from {{ source('simbis', 'medications') }}
