select payment_no as payment_id, invoice_no as invoice_id, remit_no as remittance_id, paid_at, amount, method
from {{ source('billing', 'payments') }}
