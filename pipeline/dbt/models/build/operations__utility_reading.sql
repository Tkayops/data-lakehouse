select u.facility_code as facility_id, u.utility, u.month, u.quantity, u.unit, u.cost
from {{ source('erp', 'utility_readings') }} u
