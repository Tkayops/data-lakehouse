select p.payment_no as payment_id, p.coverage_no as coverage_id, p.period_year::smallint as period_year,
       p.paid_on, p.amount
from {{ source('billing', 'premium_payments') }} p
join {{ ref('claims__coverage') }} c on c.coverage_id = p.coverage_no
