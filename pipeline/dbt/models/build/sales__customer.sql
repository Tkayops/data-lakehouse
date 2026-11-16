select customer_code as customer_id, name, type as customer_type, payer_code as org_id, region
from {{ source('erp', 'customers') }}
