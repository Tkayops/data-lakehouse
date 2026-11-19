select test_code, display, category, panel_code, unit, ref_low, ref_high, result_kind, section,
       nullif(sensitive_tag, '') as sensitive_tag
from {{ source('lis', 'tests') }}
union all
-- SIMBIS lab test catalogue (migration 036).
select test_code, display, category, panel_code, unit, ref_low, ref_high, result_kind, section, sensitive_tag
from {{ source('simbis', 'test_definitions') }}
