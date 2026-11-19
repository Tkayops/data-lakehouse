select payer_code as org_id, name, kind as org_type
from {{ source('billing', 'payers') }}
union all
-- SIMBIS payers (migration 034): insurers, TPAs and the government fund, via the payer crosswalk.
select org_id, name, org_type
from {{ source('simbis', 'organizations') }}
