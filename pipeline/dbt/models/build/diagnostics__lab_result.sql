select r.result_no as result_id, r.order_no as order_id, r.test_code, r.value_num, r.value_text, r.unit,
       r.ref_low, r.ref_high, r.flag as interpretation, r.resulted_at
from {{ source('lis', 'results') }} r
join {{ ref('diagnostics__service_request') }} s on s.order_id = r.order_no
union all
-- SIMBIS lab results (migration 036).
select lr.result_id, lr.order_id, lr.test_code, lr.value_num, lr.value_text, lr.unit, lr.ref_low, lr.ref_high,
       lr.interpretation, lr.resulted_at
from {{ source('simbis', 'lab_results') }} lr
join {{ ref('diagnostics__service_request') }} s on s.order_id = lr.order_id
-- A result whose interpretation cannot be worked out (045) is held back, not guessed (build.simbis__held_back).
where lr.interpretation is not null
