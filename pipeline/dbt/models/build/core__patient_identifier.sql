-- Patient index: every source identity, mapped to the person's Afya ID (migration 029; mpi.sync() links them before
-- the build). The hospital number is looked up by its keyed hash, so the register holds no plain identifier.
select 'ehr'::text as source_system, p.patient_no as source_patient_id,
       coalesce(per.merged_into, per.afya_id) as patient_id
from {{ source('ehr', 'patients') }} p
join {{ source('mpi', 'identifier') }} i
  on i.system = 'ehr-mrn' and i.active and i.value_hash = mpi.identifier_hash('ehr-mrn', p.patient_no)
join {{ source('mpi', 'person') }} per on per.afya_id = i.afya_id
