-- One row per person, keyed by the Afya ID (migration 029). When several source records belong to one person, the
-- most recently updated one gives the demographics — across sources, so a SIMBIS record can supersede a demo EHR one
-- for the same Afya ID. The national ID lands sealed (024), stored encrypted (022).
-- Sources: the demo EHR and SIMBIS (migration 032), each already normalised to the same columns.
with feed as (
  select 'ehr'::text as source_system, patient_no, national_id, first_name, last_name, dob, gender,
         phone, email, address, town, home_facility, confidentiality, sensitivity, updated_at
  from {{ source('ehr', 'patients') }}
  union all
  select 'simbis', patient_no, national_id, first_name, last_name, dob, gender,
         phone, email, address, town, home_facility, confidentiality, sensitivity, updated_at
  from {{ source('simbis', 'patients') }}
), opened as (
  select p.*, pi.patient_id as afya_id, nullif(trim({{ opened('p.national_id') }}), '') as national_id_plain
  from feed p
  join {{ ref('core__patient_identifier') }} pi
    on pi.source_system = p.source_system and pi.source_patient_id = p.patient_no
), ranked as (
  select o.*, row_number() over (partition by o.afya_id order by o.updated_at desc, o.source_system, o.patient_no) as rn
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
