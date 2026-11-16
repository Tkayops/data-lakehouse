-- Every encounter the research model may use: finished stays and clinic visits of eligible patients, with no
-- confidentiality or sensitivity label. visit_occurrence_id comes from the keyed stay key, so it cannot be
-- turned back into an encounter without the research key. Ephemeral, like omop_patients.
{{ config(materialized='ephemeral') }}

select a.encounter_id, e.person_id, e.shift, a.facility_id,
       {{ omop_id("governance.stay_key(a.encounter_id)") }} as visit_occurrence_id,
       case when a.admission_type = 'emergency' then 262 else 9201 end as visit_concept_id,  -- ER and inpatient; inpatient
       'inpatient:' || a.admission_type as visit_source_value,
       a.admitted_at as start_at, a.discharged_at as end_at,
       a.admit_source as admitted_from_source_value, a.discharge_disposition as discharged_to_source_value
from {{ source('omop_inpatient', 'admission') }} a
join {{ ref('omop_patients') }} e on e.patient_id = a.patient_id
where a.status <> 'cancelled' and a.discharged_at is not null
  and a.confidentiality = 'N' and cardinality(a.sensitivity) = 0
union all
select v.encounter_id, e.person_id, e.shift, v.facility_id,
       {{ omop_id("governance.stay_key(v.encounter_id)") }},
       9202,  -- outpatient visit
       'outpatient:' || v.department,
       coalesce(v.arrived_at, v.scheduled_at), coalesce(v.arrived_at, v.scheduled_at),
       v.referral_source, null
from {{ source('omop_outpatient', 'visit') }} v
join {{ ref('omop_patients') }} e on e.patient_id = v.patient_id
where v.status = 'finished'
  and v.confidentiality = 'N' and cardinality(v.sensitivity) = 0
