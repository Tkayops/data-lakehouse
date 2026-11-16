select b.booking_no as booking_id, a.encounter_id, a.facility_id, b.procedure_code, b.theatre, b.scheduled_start,
       b.scheduled_end, b.status, b.cancellation_reason, b.procedure_no as procedure_id, b.updated_at as source_recorded_at
from {{ source('ehr', 'theatre_bookings') }} b
join {{ ref('clinical_inpatient__admission') }} a on a.encounter_id = 'ehr:' || b.admission_no
