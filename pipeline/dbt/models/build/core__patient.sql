-- One row per person. When two source records share a national ID, the most recently updated wins.
-- The national ID lands sealed (migration 024) and is stored encrypted (022); dbt connects with hdw.column_key.
with opened as (
  select p.*, nullif(trim({{ opened('p.national_id') }}), '') as national_id_plain
  from {{ source('ehr', 'patients') }} p
), ranked as (
  select o.*, {{ enterprise_id('o.national_id_plain', "'ehr'", 'o.patient_no') }} as enterprise_id,
         row_number() over (partition by {{ enterprise_id('o.national_id_plain', "'ehr'", 'o.patient_no') }}
                            order by o.updated_at desc, o.patient_no) as rn
  from opened o
)
select enterprise_id as patient_id,
       governance.research_id(enterprise_id) as research_id,
       first_name as given_name, last_name as family_name, governance.protect(national_id_plain) as national_id,
       dob as birth_date,
       case gender when 'M' then 'male' when 'F' then 'female' when 'O' then 'other' else 'unknown' end as sex,
       phone, email, address as address_line, town as city, home_facility as home_facility_id,
       confidentiality::char(1) as confidentiality, {{ tag_array('sensitivity') }} as sensitivity,
       updated_at as source_updated_at
from ranked where rn = 1
