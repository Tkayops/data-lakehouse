select facility_code as facility_id, name, type as facility_type, region, beds, ownership
from {{ source('ehr', 'facilities') }}
union all
-- SIMBIS locations (migration 034), keyed SMB-<locationcode>.
select facility_id, name, facility_type, region, beds, ownership
from {{ source('simbis', 'facilities') }}
