select r.report_no as report_id, r.order_no as order_id, s.patient_id, s.encounter_id, s.facility_id,
       r.report_type, r.section, r.status, r.issued_at, r.conclusion,
       r.confidentiality::char(1) as confidentiality, {{ tag_array('r.sensitivity') }} as sensitivity,
       r.updated_at as source_recorded_at
from {{ source('lis', 'reports') }} r
join {{ ref('diagnostics__service_request') }} s on s.order_id = r.order_no
union all
-- SIMBIS radiology reports (migration 036).
-- Section and status onto the warehouse vocabulary (045): a radiology report's section is imaging; SIMBIS
-- 'completed' (or anything not marked pending/amended) is a final report.
select r.report_id, r.order_id, s.patient_id, s.encounter_id, s.facility_id, r.report_type,
       coalesce(r.section, 'imaging') as section,
       case when lower(r.status) in ('amended', 'corrected') then 'amended'
            when lower(r.status) in ('pending', 'preliminary', 'draft', 'in progress') then 'preliminary'
            else 'final' end as status,
       r.issued_at, r.conclusion, r.confidentiality::char(1), {{ tag_array('r.sensitivity') }}, r.source_recorded_at
from {{ source('simbis', 'diagnostic_reports') }} r
join {{ ref('diagnostics__service_request') }} s on s.order_id = r.order_id
