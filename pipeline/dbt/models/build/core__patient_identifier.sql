-- Patient index: every source identity, mapped to the person's Afya ID (migration 029; mpi.sync() links them before
-- the build). Each source's hospital number is looked up by its keyed hash, so the register holds no plain identifier.
-- Sources: the demo EHR ('ehr-mrn') and SIMBIS ('simbis-mrn', migration 032). Add a source by adding a branch here.
with feed as (
  select 'ehr'::text as source_system, 'ehr-mrn'::text as id_system, patient_no
  from {{ source('ehr', 'patients') }}
  union all
  select 'simbis', 'simbis-mrn', patient_no
  from {{ source('simbis', 'patients') }}
)
select f.source_system, f.patient_no as source_patient_id,
       coalesce(per.merged_into, per.afya_id) as patient_id
from feed f
join {{ source('mpi', 'identifier') }} i
  on i.system = f.id_system and i.active and i.value_hash = mpi.identifier_hash(f.id_system, f.patient_no)
join {{ source('mpi', 'person') }} per on per.afya_id = i.afya_id
