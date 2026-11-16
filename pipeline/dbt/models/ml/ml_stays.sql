-- Every non-cancelled admission, with the reasons it may not be used for research.
-- Ephemeral: inlined into the ML models and never stored, because it still carries identifiers.
-- The rules match what the data_scientist role gets through the API (policy/hdw/data.json): no active
-- refusal covering research (HRESCH), and no confidentiality or sensitivity label on the stay or the patient.
{{ config(materialized='ephemeral') }}

select a.encounter_id, a.patient_id, p.research_id, p.birth_date, p.sex,
       a.facility_id, a.admission_type, a.admitted_at, a.discharged_at, a.discharge_disposition,
       exists (select 1 from {{ source('ml_governance', 'consent') }} c
                where c.patient_id = a.patient_id and c.status = 'active' and c.provision_type = 'deny'
                  and c.period_start <= current_date and (c.period_end is null or c.period_end >= current_date)
                  and (cardinality(c.purposes) = 0 or 'HRESCH' = any (c.purposes))) as research_refused,
       not (a.confidentiality = 'N' and cardinality(a.sensitivity) = 0
            and p.confidentiality = 'N' and cardinality(p.sensitivity) = 0) as restricted
from {{ source('ml_inpatient', 'admission') }} a
join {{ source('ml_core', 'patient') }} p on p.patient_id = a.patient_id
where a.status <> 'cancelled'
