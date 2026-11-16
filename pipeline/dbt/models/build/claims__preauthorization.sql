-- FHIR Claim (use = preauthorization) with its ClaimResponse.
select a.preauth_no as preauth_id, a.coverage_no as coverage_id, c.patient_id, c.payer_org,
       case when a.encounter_ref is not null then 'ehr:' || a.encounter_ref end as encounter_id,
       a.facility_code as facility_id, a.requested_at, a.service_category, a.service_description,
       a.requested_amount, a.approved_amount, a.status, a.decided_at, a.approver_name,
       a.updated_at as source_recorded_at
from {{ source('billing', 'preauthorizations') }} a
join {{ ref('claims__coverage') }} c on c.coverage_id = a.coverage_no
