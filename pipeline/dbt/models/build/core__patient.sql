-- One row per person. When two source records share a national ID, the most recently updated wins.
-- The national ID is stored encrypted (migration 022; dbt connects with hdw.column_key).
with ranked as (
  select p.*, {{ enterprise_id('p.national_id', "'ehr'", 'p.patient_no') }} as enterprise_id,
         row_number() over (partition by {{ enterprise_id('p.national_id', "'ehr'", 'p.patient_no') }}
                            order by p.updated_at desc, p.patient_no) as rn
  from {{ source('ehr', 'patients') }} p
)
select enterprise_id as patient_id,
       governance.research_id(enterprise_id) as research_id,
       first_name as given_name, last_name as family_name, governance.protect(nullif(trim(national_id), '')) as national_id,
       dob as birth_date,
       case gender when 'M' then 'male' when 'F' then 'female' when 'O' then 'other' else 'unknown' end as sex,
       phone, email, address as address_line, town as city, home_facility as home_facility_id,
       confidentiality::char(1) as confidentiality, {{ tag_array('sensitivity') }} as sensitivity,
       updated_at as source_updated_at
from ranked where rn = 1
