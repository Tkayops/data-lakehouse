-- Shifts planned and worked per ward, role and month, and the share filled.
select month, facility_id, ward, staff_role, planned_shifts, worked_shifts,
       round(100.0 * worked_shifts / nullif(planned_shifts, 0), 1) as fill_rate_pct
from {{ source('live_operations', 'ward_staffing') }}
