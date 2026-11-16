-- OMOP CDM 5.4 PERSON. Year and month of birth only, from the shifted birth date; anyone aged 90 or over is
-- reported as born 90 years ago. Race and ethnicity are not recorded in the sources.
select e.person_id,
       case e.sex when 'male' then 8507 when 'female' then 8532 else 0 end as gender_concept_id,
       case when age(current_date, e.birth_date) >= interval '90 years' then extract(year from current_date)::int - 90
            else extract(year from {{ shifted('e.birth_date') }})::int end as year_of_birth,
       case when age(current_date, e.birth_date) < interval '90 years'
            then extract(month from {{ shifted('e.birth_date') }})::int end as month_of_birth,
       null::integer as day_of_birth,
       null::timestamp as birth_datetime,
       0 as race_concept_id,
       0 as ethnicity_concept_id,
       null::bigint as location_id,
       null::bigint as provider_id,
       {{ omop_id("'site:' || e.home_facility_id") }} as care_site_id,
       e.research_id as person_source_value,
       e.sex as gender_source_value,
       0 as gender_source_concept_id,
       null::varchar(50) as race_source_value,
       0 as race_source_concept_id,
       null::varchar(50) as ethnicity_source_value,
       0 as ethnicity_source_concept_id
from {{ ref('omop_patients') }} e
