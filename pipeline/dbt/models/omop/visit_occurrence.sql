-- OMOP CDM 5.4 VISIT_OCCURRENCE: finished hospital stays (9201, or 262 through the emergency department) and
-- attended clinic visits (9202). Dates shifted per patient.
select v.visit_occurrence_id, v.person_id, v.visit_concept_id,
       {{ shifted('v.start_at') }}::date as visit_start_date,
       ({{ shifted('v.start_at') }} at time zone 'UTC') as visit_start_datetime,
       {{ shifted('v.end_at') }}::date as visit_end_date,
       ({{ shifted('v.end_at') }} at time zone 'UTC') as visit_end_datetime,
       32817 as visit_type_concept_id,  -- EHR
       null::bigint as provider_id,
       {{ omop_id("'site:' || v.facility_id") }} as care_site_id,
       v.visit_source_value,
       0 as visit_source_concept_id,
       0 as admitted_from_concept_id,
       v.admitted_from_source_value,
       0 as discharged_to_concept_id,
       v.discharged_to_source_value,
       null::bigint as preceding_visit_occurrence_id
from {{ ref('omop_encounters') }} v
