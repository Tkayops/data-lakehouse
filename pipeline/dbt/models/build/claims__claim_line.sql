select claim_no as claim_id, line_no, item_code as product_id, icd10 as icd10_code, service_date,
       qty as quantity, billed, approved
from {{ source('billing', 'claim_lines') }}
