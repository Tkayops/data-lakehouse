select entry_no as entry_id, posted_on, account_code, account_name, cost_center, debit, credit, memo as description
from {{ source('erp', 'gl_entries') }}
