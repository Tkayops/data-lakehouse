-- FHIR ServiceRequest. The lab system uses the EHR's patient and encounter numbers.
select o.order_no as order_id, pi.patient_id, 'ehr:' || o.encounter_ref as encounter_id, o.facility_code as facility_id,
       o.ordering_provider as requester_provider_id, o.test_code, o.reason_icd10, o.ordered_at, o.priority, o.status,
       o.confidentiality::char(1) as confidentiality, {{ tag_array('o.sensitivity') }} as sensitivity,
       o.updated_at as source_recorded_at
from {{ source('lis', 'orders') }} o
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = o.patient_no
