-- Every source patient record is linked to an Afya ID by mpi.sync() before the build: none may be left out.
select p.patient_no
from {{ source('ehr', 'patients') }} p
left join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = p.patient_no
where pi.patient_id is null
