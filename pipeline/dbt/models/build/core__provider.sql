select provider_code as provider_id, full_name as name, specialty, facility_code as facility_id
from {{ source('ehr', 'providers') }}
union all
-- SIMBIS doctors (migration 034), keyed SMB-<doctorcode>.
select provider_id, name, specialty, facility_id
from {{ source('simbis', 'providers') }}
