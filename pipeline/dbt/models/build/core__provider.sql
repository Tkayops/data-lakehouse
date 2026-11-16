select provider_code as provider_id, full_name as name, specialty, facility_code as facility_id
from {{ source('ehr', 'providers') }}
