select 'ehr:' || a.admission_no as encounter_id, 'IMP'::text as encounter_class, pi.patient_id,
       a.facility_code as facility_id, a.admitted_at as started_at,
       a.confidentiality::char(1) as confidentiality, {{ tag_array('a.sensitivity') }} as sensitivity
from {{ source('ehr', 'admissions') }} a
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = a.patient_no
union all
select 'ehr:' || v.visit_no, 'AMB', pi.patient_id, v.facility_code, v.scheduled_at,
       v.confidentiality::char(1), {{ tag_array('v.sensitivity') }}
from {{ source('ehr', 'visits') }} v
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = v.patient_no
union all
-- SIMBIS outpatient visits (migration 033); sensitivity derived from the clinic/department by the crosswalk.
select 'simbis:' || sv.visitcode, 'AMB', pi.patient_id, sv.facility_id, sv.started_at,
       sv.confidentiality::char(1), {{ tag_array('sv.sensitivity') }}
from {{ source('simbis', 'visits') }} sv
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'simbis' and pi.source_patient_id = sv.patientcode
union all
-- SIMBIS inpatient encounters (migration 035).
select ad.encounter_id, 'IMP', pi.patient_id, ad.facility_id, ad.admitted_at,
       ad.confidentiality::char(1), {{ tag_array('ad.sensitivity') }}
from {{ source('simbis', 'admissions') }} ad
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'simbis' and pi.source_patient_id = ad.patientcode
