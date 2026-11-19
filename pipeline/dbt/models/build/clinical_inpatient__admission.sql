select 'ehr:' || a.admission_no as encounter_id, pi.patient_id, a.facility_code as facility_id,
       a.attending_provider as attending_provider_id, a.ward, a.admit_type as admission_type,
       a.admitted_at, a.discharged_at, a.disposition as discharge_disposition, a.status,
       a.confidentiality::char(1) as confidentiality, {{ tag_array('a.sensitivity') }} as sensitivity,
       a.clinical_note as note, a.updated_at as source_recorded_at,
       a.admit_source, a.referred_from as referred_from_facility_id, a.discharged_to as discharged_to_facility_id
from {{ source('ehr', 'admissions') }} a
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = a.patient_no
union all
-- SIMBIS inpatient admissions (migration 035).
select ad.encounter_id, pi.patient_id, ad.facility_id, ad.attending_provider_id, ad.ward, ad.admission_type,
       ad.admitted_at, ad.discharged_at, ad.discharge_disposition, ad.status,
       ad.confidentiality::char(1), {{ tag_array('ad.sensitivity') }}, ad.note, ad.source_recorded_at,
       null::text as admit_source, null::text as referred_from_facility_id, null::text as discharged_to_facility_id
from {{ source('simbis', 'admissions') }} ad
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'simbis' and pi.source_patient_id = ad.patientcode
