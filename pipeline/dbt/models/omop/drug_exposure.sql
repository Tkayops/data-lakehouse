-- OMOP CDM 5.4 DRUG_EXPOSURE: completed prescriptions of eligible patients, by ATC code. Prescriptions with a
-- label, a sensitive reason, or from an encounter the model may not use are left out.
-- enc is materialized: inlined, the keyed stay key was worked out again for every prescription (10 minutes).
with enc as materialized (select * from {{ ref('omop_encounters') }}),
atc as materialized (select * from {{ ref('omop_concept_map') }} where family = 'ATC')
select {{ omop_id("'drug:' || q.prescription_id") }} as drug_exposure_id,
       e.person_id,
       0 as drug_concept_id,  -- ATC is a class, not a drug: needs RxNorm mapping by ingredient (not yet)
       {{ shifted('q.prescribed_at', 'e.shift') }}::date as drug_exposure_start_date,
       ({{ shifted('q.prescribed_at', 'e.shift') }} at time zone 'UTC') as drug_exposure_start_datetime,
       ({{ shifted('q.prescribed_at', 'e.shift') }}::date + greatest(coalesce(q.duration_days, 1), 1) - 1) as drug_exposure_end_date,
       null::timestamp as drug_exposure_end_datetime,
       null::date as verbatim_end_date,
       32817 as drug_type_concept_id,
       null::varchar(20) as stop_reason,
       null::integer as refills,
       q.quantity,
       q.duration_days as days_supply,
       q.dosage_text as sig,
       0 as route_concept_id,
       null::varchar(50) as lot_number,
       null::bigint as provider_id,
       v.visit_occurrence_id,
       null::bigint as visit_detail_id,
       coalesce(pr.atc_code, q.product_id) as drug_source_value,
       coalesce(a.source_concept_id, 0) as drug_source_concept_id,
       m.route as route_source_value,
       pr.unit as dose_unit_source_value
from {{ source('omop_pharmacy', 'medication_request') }} q
join {{ ref('omop_patients') }} e on e.patient_id = q.patient_id
left join enc v on v.encounter_id = q.encounter_id
left join {{ source('omop_core', 'product') }} pr on pr.product_id = q.product_id
left join {{ source('omop_pharmacy', 'medication') }} m on m.product_id = q.product_id
left join atc a on a.concept_code = pr.atc_code
where q.status = 'completed'
  and q.confidentiality = 'N' and cardinality(q.sensitivity) = 0
  and coalesce(q.reason_icd10, '') !~ '{{ var("ml_sensitive_icd10") }}'
  and (q.encounter_id is null or v.visit_occurrence_id is not null)
