select payer_code as org_id, name, kind as org_type
from {{ source('billing', 'payers') }}
