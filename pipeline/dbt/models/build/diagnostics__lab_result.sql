select r.result_no as result_id, r.order_no as order_id, r.test_code, r.value_num, r.value_text, r.unit,
       r.ref_low, r.ref_high, r.flag as interpretation, r.resulted_at
from {{ source('lis', 'results') }} r
join {{ ref('diagnostics__service_request') }} s on s.order_id = r.order_no
