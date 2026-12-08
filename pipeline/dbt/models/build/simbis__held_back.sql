-- TEMPORARY (migration 045; patient-register drops added in the audit branch): what the SIMBIS build held back or placed on a placeholder, so nothing is lost silently.
-- One row per reason: how many source rows, and up to five example keys to look up in staging. Not published
-- (it is not in publish_order); read it in build after a run:  select * from build.simbis__held_back;
with lab as (
  select result_id as k from {{ source('simbis', 'lab_results') }} where interpretation is null
), bills as (
  select iv.invoice_id as k
  from {{ source('simbis', 'invoices') }} iv
  left join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'simbis' and pi.source_patient_id = iv.patientcode
  where pi.patient_id is null
), orders as (
  select o.order_id as k
  from (select order_id, encounter_id from {{ source('simbis', 'lab_orders') }}
        union all
        select order_id, encounter_id from {{ source('simbis', 'radiology_orders') }}) o
  left join {{ ref('core__encounter') }} e on e.encounter_id = o.encounter_id
  where e.encounter_id is null
), no_test as (
  select order_id as k
  from (select order_id, test_code from {{ source('simbis', 'lab_orders') }}
        union all
        select order_id, test_code from {{ source('simbis', 'radiology_orders') }}) o
  where o.test_code is null
), orphan_dx as (
  select d.diagnosis_id as k
  from {{ source('simbis', 'visit_diagnoses') }} d
  left join {{ ref('clinical_outpatient__visit') }} v on v.encounter_id = d.encounter_id
  where v.encounter_id is null
), unknown_doctor as (
  select visitcode as k
  from {{ source('simbis', 'visits') }} sv
  left join {{ ref('core__provider') }} pr on pr.provider_id = sv.provider_code
  where sv.provider_code is not null and pr.provider_id is null
), unknown_place as (
  select visitcode as k from {{ source('simbis', 'visits') }} where facility_id = 'SMB-UNKNOWN'
), no_patient as (
  select 'core.encounter and clinical_outpatient.visit'::text as model, visitcode::text as k from {{ source('simbis', 'visits') }} x
  where not exists (select 1 from {{ ref('core__patient_identifier') }} pi where pi.source_system = 'simbis' and pi.source_patient_id = x.patientcode)
  union all
  select 'core.encounter and clinical_inpatient.admission'::text as model, encounter_id::text as k from {{ source('simbis', 'admissions') }} x
  where not exists (select 1 from {{ ref('core__patient_identifier') }} pi where pi.source_system = 'simbis' and pi.source_patient_id = x.patientcode)
  union all
  select 'claims.claim'::text as model, claim_id::text as k from {{ source('simbis', 'claims') }} x
  where not exists (select 1 from {{ ref('core__patient_identifier') }} pi where pi.source_system = 'simbis' and pi.source_patient_id = x.patientcode)
  union all
  select 'claims.coverage'::text as model, coverage_id::text as k from {{ source('simbis', 'coverages') }} x
  where not exists (select 1 from {{ ref('core__patient_identifier') }} pi where pi.source_system = 'simbis' and pi.source_patient_id = x.patientcode)
  union all
  select 'pharmacy.medication_request'::text as model, prescription_id::text as k from {{ source('simbis', 'medication_requests') }} x
  where not exists (select 1 from {{ ref('core__patient_identifier') }} pi where pi.source_system = 'simbis' and pi.source_patient_id = x.patientcode)
  union all
  select 'diagnostics.service_request (lab orders)'::text as model, order_id::text as k from {{ source('simbis', 'lab_orders') }} x
  where not exists (select 1 from {{ ref('core__patient_identifier') }} pi where pi.source_system = 'simbis' and pi.source_patient_id = x.patientcode)
  union all
  select 'diagnostics.service_request (radiology orders)'::text as model, order_id::text as k from {{ source('simbis', 'radiology_orders') }} x
  where not exists (select 1 from {{ ref('core__patient_identifier') }} pi where pi.source_system = 'simbis' and pi.source_patient_id = x.patientcode)
)
select 'held back: lab result with no interpretation (no number in a reference range, no known text result)'::text as reason,
       count(*) as source_rows, (array_agg(k order by k))[1:5] as example_keys from lab
union all
select 'held back: bill whose patient code is not in the identity register', count(*), (array_agg(k order by k))[1:5] from bills
union all
select 'held back: lab/radiology order whose visit is not an encounter (so no facility)', count(*), (array_agg(k order by k))[1:5] from orders
union all
select 'held back: lab/radiology order with no item code (names no test)', count(*), (array_agg(k order by k))[1:5] from no_test
union all
select 'held back: outpatient diagnosis whose visit did not come through', count(*), (array_agg(k order by k))[1:5] from orphan_dx
union all
select 'kept, doctor left blank: visit whose doctor code is not in the SIMBIS doctor list', count(*), (array_agg(k order by k))[1:5] from unknown_doctor
union all
select 'kept, on placeholder SMB-UNKNOWN: visit whose location could not be worked out', count(*), (array_agg(k order by k))[1:5] from unknown_place
union all
select 'held back: ' || m.model || ' rows whose patient code is not in the identity register', count(np.k), (array_agg(np.k order by np.k))[1:5]
from (values ('core.encounter and clinical_outpatient.visit'), ('core.encounter and clinical_inpatient.admission'), ('claims.claim'),
             ('claims.coverage'), ('pharmacy.medication_request'), ('diagnostics.service_request (lab orders)'),
             ('diagnostics.service_request (radiology orders)')) m(model)
left join no_patient np on np.model = m.model
group by m.model
