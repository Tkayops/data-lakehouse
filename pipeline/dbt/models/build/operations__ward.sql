select w.facility_code as facility_id, w.ward, w.ward_type, w.beds
from {{ source('ehr', 'wards') }} w
