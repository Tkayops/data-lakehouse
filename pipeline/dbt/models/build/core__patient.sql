-- One row per person, keyed by the Afya ID (migration 029). When several source records belong to one person, the
-- most recently updated one gives the demographics. The national ID lands sealed (024), stored encrypted (022).
with opened as (
  select p.*, pi.patient_id as afya_id, nullif(trim({{ opened('p.national_id') }}), '') as national_id_plain
  from {{ source('ehr', 'patients') }} p
  join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = p.patient_no
), ranked as (
  select o.*, row_number() over (partition by o.afya_id order by o.updated_at desc, o.patient_no) as rn
  from opened o
)
select afya_id as patient_id,
       governance.research_id(afya_id) as research_id,
       first_name as given_name, last_name as family_name, governance.protect(national_id_plain) as national_id,
       dob as birth_date,
       case gender when 'M' then 'male' when 'F' then 'female' when 'O' then 'other' else 'unknown' end as sex,
       phone, email, address as address_line, town as city, home_facility as home_facility_id,
       confidentiality::char(1) as confidentiality, {{ tag_array('sensitivity') }} as sensitivity,
       updated_at as source_updated_at
from ranked where rn = 1
