-- Patients who may appear in the research model, with their OMOP person_id and date shift.
-- Ephemeral: inlined into the OMOP tables and never stored, because it still carries the patient ID.
-- Same rules as the ML zone (models/ml/ml_stays.sql): no active refusal covering research (HRESCH), and no
-- confidentiality or sensitivity label on the patient.
{{ config(materialized='ephemeral') }}

select p.patient_id, p.research_id, p.birth_date, p.sex, p.home_facility_id,
       {{ omop_id("'person:' || p.research_id") }} as person_id,
       governance.date_shift_days(p.patient_id) as shift
from {{ source('omop_core', 'patient') }} p
where p.confidentiality = 'N' and cardinality(p.sensitivity) = 0
  and not exists (select 1 from {{ source('omop_governance', 'consent') }} c
                   where c.patient_id = p.patient_id and c.status = 'active' and c.provision_type = 'deny'
                     and c.period_start <= current_date and (c.period_end is null or c.period_end >= current_date)
                     and (cardinality(c.purposes) = 0 or 'HRESCH' = any (c.purposes)))
