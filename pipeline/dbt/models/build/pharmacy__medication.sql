select i.item_code as product_id, i.dose_form, i.route
from {{ source('erp', 'items') }} i
where i.category = 'drug' and i.dose_form is not null
union all
-- SIMBIS drug products (migration 037).
-- SIMBIS has no dose form for some drugs: say so rather than invent one (045).
select product_id, coalesce(dose_form, 'unspecified'), route
from {{ source('simbis', 'medications') }}
