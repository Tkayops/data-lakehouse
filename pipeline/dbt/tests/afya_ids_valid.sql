-- Every published patient carries a well-formed Afya ID (format and check character, migration 029).
select patient_id from {{ ref('core__patient') }} where not mpi.valid_afya_id(patient_id)
