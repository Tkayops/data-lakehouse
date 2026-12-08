-- FHIR ServiceRequest. The lab system uses the EHR's patient and encounter numbers.
select o.order_no as order_id, pi.patient_id, 'ehr:' || o.encounter_ref as encounter_id, o.facility_code as facility_id,
       o.ordering_provider as requester_provider_id, o.test_code, o.reason_icd10, o.ordered_at, o.priority, o.status,
       o.confidentiality::char(1) as confidentiality, {{ tag_array('o.sensitivity') }} as sensitivity,
       o.updated_at as source_recorded_at
from {{ source('lis', 'orders') }} o
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = o.patient_no
union all
-- SIMBIS lab and radiology orders (migration 036). The facility is the order's visit's (045); an order whose visit
-- is not in core.encounter has no facility and is held back (build.simbis__held_back).
select o.order_id, pi.patient_id, o.encounter_id, e.facility_id, null::text as requester_provider_id,
       o.test_code, null::text as reason_icd10, o.ordered_at,
       -- SIMBIS records no urgency, and an order with a result row was carried out (045).
       'routine'::text as priority,
       case when lower(o.status) in ('cancelled', 'canceled', 'void', 'rejected') then 'cancelled' else 'completed' end as status,
       o.confidentiality::char(1), {{ tag_array('o.sensitivity') }}, o.source_recorded_at
from (
  select order_id, patientcode, encounter_id, test_code, ordered_at, status, confidentiality, sensitivity, source_recorded_at
  from {{ source('simbis', 'lab_orders') }}
  union all
  select order_id, patientcode, encounter_id, test_code, ordered_at, status, confidentiality, sensitivity, source_recorded_at
  from {{ source('simbis', 'radiology_orders') }}
) o
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'simbis' and pi.source_patient_id = o.patientcode
join {{ ref('core__encounter') }} e on e.encounter_id = o.encounter_id
where o.test_code is not null   -- an order with no item code names no test: held back (045)
