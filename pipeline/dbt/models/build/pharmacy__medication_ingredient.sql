select g.item_code as product_id, g.ingredient, g.strength_value, g.strength_unit
from {{ source('erp', 'item_ingredients') }} g
join {{ ref('pharmacy__medication') }} m on m.product_id = g.item_code
