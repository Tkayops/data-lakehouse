-- OMOP CDM 5.4 CARE_SITE: the facilities.
select {{ omop_id("'site:' || f.facility_id") }} as care_site_id,
       f.name as care_site_name,
       0 as place_of_service_concept_id,
       null::bigint as location_id,
       f.facility_id as care_site_source_value,
       f.facility_type as place_of_service_source_value
from {{ source('omop_core', 'facility') }} f
