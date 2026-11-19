select c.claim_no as claim_id, pi.patient_id, c.coverage_no as coverage_id, c.payer_code as payer_org,
       'ehr:' || c.encounter_ref as encounter_id, c.facility_code as facility_id, c.submitted_at, c.status,
       c.billed as total_billed, c.approved as total_approved, c.denial_reason,
       coalesce(e.confidentiality, 'N')::char(1) as confidentiality, coalesce(e.sensitivity, '{}'::text[]) as sensitivity,
       c.updated_at as source_recorded_at
from {{ source('billing', 'claims') }} c
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = c.patient_no
left join {{ ref('core__encounter') }} e on e.encounter_id = 'ehr:' || c.encounter_ref
union all
-- SIMBIS NHIF/SHA claims (migration 038).
select c.claim_id, pi.patient_id, c.coverage_id, c.payer_org, c.encounter_id, c.facility_id, c.submitted_at, c.status,
       c.total_billed, c.total_approved, c.denial_reason,
       coalesce(e.confidentiality, 'N')::char(1), coalesce(e.sensitivity, '{}'::text[]), c.source_recorded_at
from {{ source('simbis', 'claims') }} c
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'simbis' and pi.source_patient_id = c.patientcode
left join {{ ref('core__encounter') }} e on e.encounter_id = c.encounter_id
