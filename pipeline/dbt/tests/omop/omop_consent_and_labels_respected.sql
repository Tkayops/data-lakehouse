-- No patient who refused research use, and no restricted or labelled patient, may appear in the research model.
select o.person_id
from {{ ref('person') }} o
join {{ source('omop_core', 'patient') }} p on p.research_id = o.person_source_value
where p.confidentiality <> 'N'
   or cardinality(p.sensitivity) > 0
   or exists (select 1 from {{ source('omop_governance', 'consent') }} c
               where c.patient_id = p.patient_id and c.status = 'active' and c.provision_type = 'deny'
                 and c.period_start <= current_date and (c.period_end is null or c.period_end >= current_date)
                 and (cardinality(c.purposes) = 0 or 'HRESCH' = any (c.purposes)))
