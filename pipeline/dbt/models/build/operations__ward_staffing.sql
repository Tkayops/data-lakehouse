select s.facility_code as facility_id, s.ward, s.month, s.staff_role, s.planned_shifts, s.worked_shifts
from {{ source('erp', 'ward_staffing') }} s
join {{ ref('operations__ward') }} w on w.facility_id = s.facility_code and w.ward = s.ward
