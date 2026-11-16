select facility_code as facility_id, name, type as facility_type, region, beds, ownership
from {{ source('ehr', 'facilities') }}
