select facility_code as facility_id, name, type as facility_type, region, beds, ownership
from {{ source('ehr', 'facilities') }}
union all
-- SIMBIS locations (migration 034), keyed SMB-<locationcode>.
select facility_id, name, facility_type, region, beds, ownership
from {{ source('simbis', 'facilities') }}
union all
-- Placeholder for SIMBIS visits whose location could not be worked out (migration 045). Only while SIMBIS is on.
select 'SMB-UNKNOWN', 'SIMBIS - location not recorded', 'unknown', null, null, null
where governance.simbis_enabled()
