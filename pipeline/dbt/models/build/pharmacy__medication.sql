select i.item_code as product_id, i.dose_form, i.route
from {{ source('erp', 'items') }} i
where i.category = 'drug' and i.dose_form is not null
