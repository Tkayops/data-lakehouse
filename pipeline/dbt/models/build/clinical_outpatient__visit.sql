select 'ehr:' || v.visit_no as encounter_id, pi.patient_id, v.facility_code as facility_id, v.provider_code as provider_id,
       v.department, v.scheduled_at, v.arrived_at, v.status,
       v.confidentiality::char(1) as confidentiality, {{ tag_array('v.sensitivity') }} as sensitivity,
       v.clinical_note as note, v.updated_at as source_recorded_at,
       v.referral_source, v.referred_to as referred_to_facility_id, v.advice, v.follow_up_days as follow_up_in_days
from {{ source('ehr', 'visits') }} v
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = v.patient_no
union all
-- SIMBIS outpatient visits (migration 033). SIMBIS has no arrival time, advice or follow-up fields; left null.
-- A doctor code missing from the SIMBIS doctor list is left blank rather than pointing at nothing (045).
select 'simbis:' || sv.visitcode as encounter_id, pi.patient_id, sv.facility_id, pr.provider_id,
       sv.department, sv.started_at as scheduled_at, sv.started_at as arrived_at, sv.status,
       sv.confidentiality::char(1) as confidentiality, {{ tag_array('sv.sensitivity') }} as sensitivity,
       sv.note, sv.source_recorded_at,
       sv.referral_source, null::text as referred_to_facility_id, null::text as advice, null::int as follow_up_in_days
from {{ source('simbis', 'visits') }} sv
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'simbis' and pi.source_patient_id = sv.patientcode
left join {{ ref('core__provider') }} pr on pr.provider_id = sv.provider_code
