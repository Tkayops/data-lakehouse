-- No patient who refused research use, and no restricted patient, may appear in the ML zone.
select f.stay_key
from {{ ref('readmission_features') }} f
join {{ source('ml_core', 'patient') }} p on p.research_id = f.research_id
where p.confidentiality <> 'N'
   or cardinality(p.sensitivity) > 0
   or exists (select 1 from {{ source('ml_governance', 'consent') }} c
               where c.patient_id = p.patient_id and c.status = 'active' and c.provision_type = 'deny'
                 and c.period_start <= current_date and (c.period_end is null or c.period_end >= current_date)
                 and (cardinality(c.purposes) = 0 or 'HRESCH' = any (c.purposes)))
