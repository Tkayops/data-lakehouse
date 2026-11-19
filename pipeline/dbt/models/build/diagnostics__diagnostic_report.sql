select r.report_no as report_id, r.order_no as order_id, s.patient_id, s.encounter_id, s.facility_id,
       r.report_type, r.section, r.status, r.issued_at, r.conclusion,
       r.confidentiality::char(1) as confidentiality, {{ tag_array('r.sensitivity') }} as sensitivity,
       r.updated_at as source_recorded_at
from {{ source('lis', 'reports') }} r
join {{ ref('diagnostics__service_request') }} s on s.order_id = r.order_no
union all
-- SIMBIS radiology reports (migration 036).
select r.report_id, r.order_id, s.patient_id, s.encounter_id, s.facility_id, r.report_type, r.section, r.status,
       r.issued_at, r.conclusion, r.confidentiality::char(1), {{ tag_array('r.sensitivity') }}, r.source_recorded_at
from {{ source('simbis', 'diagnostic_reports') }} r
join {{ ref('diagnostics__service_request') }} s on s.order_id = r.order_id
