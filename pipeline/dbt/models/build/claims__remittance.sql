select remit_no as remittance_id, claim_no as claim_id, payer_code as payer_org, paid_at, amount
from {{ source('billing', 'remittances') }}
