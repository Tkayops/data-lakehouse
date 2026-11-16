select facility_code as facility_id, name, type as facility_type, region, beds
from {{ source('ehr', 'facilities') }}
