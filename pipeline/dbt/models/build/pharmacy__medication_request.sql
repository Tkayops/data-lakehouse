-- FHIR MedicationRequest. Prescriptions name the ERP's item codes, which are the warehouse's product IDs.
select p.prescription_no as prescription_id, pi.patient_id, 'ehr:' || p.encounter_ref as encounter_id, p.facility_code as facility_id,
       p.prescriber as prescriber_provider_id, p.item_code as product_id, p.dose_text as dosage_text, p.qty as quantity,
       p.duration_days, p.reason_icd10, p.prescribed_at, p.status,
       p.confidentiality::char(1) as confidentiality, {{ tag_array('p.sensitivity') }} as sensitivity,
       p.updated_at as source_recorded_at
from {{ source('ehr', 'prescriptions') }} p
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = p.patient_no
union all
-- SIMBIS prescriptions (migration 037).
select mr.prescription_id, pi.patient_id, mr.encounter_id, mr.facility_id, mr.prescriber_provider_id, mr.product_id,
       mr.dosage_text, mr.quantity, mr.duration_days, mr.reason_icd10, mr.prescribed_at, mr.status,
       mr.confidentiality::char(1), {{ tag_array('mr.sensitivity') }}, mr.source_recorded_at
from {{ source('simbis', 'medication_requests') }} mr
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'simbis' and pi.source_patient_id = mr.patientcode
