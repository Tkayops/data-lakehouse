select vendor_code as vendor_id, name, country
from {{ source('erp', 'vendors') }}
