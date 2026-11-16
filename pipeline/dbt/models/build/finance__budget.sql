select cost_center, month, account_code, amount
from {{ source('erp', 'budgets') }}
