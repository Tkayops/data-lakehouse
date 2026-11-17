-- The 30-day readmission features of any finished stay, for scoring one stay at a time in the Data API
-- (POST /fhir/Encounter/{id}/$readmission-risk). The same SQL as training (macros/readmission.sql), so the model
-- sees the same features it was trained on.
-- A security_invoker view: it runs with the caller's rights, so row-level security (facility, consent, labels)
-- decides which stays, earlier stays and visits count, exactly as for a FHIR read. Not de-identified: it is read only
-- by the API, for care. The CTEs are not materialized, so a lookup of one stay computes one stay.
{{ config(materialized='view', post_hook=[
    "alter view {{ this }} set (security_invoker = true)",
    "grant usage on schema {{ this.schema }} to hdw_api",
    "grant select on {{ this }} to hdw_api"]) }}

with history as not materialized (
  select a.encounter_id, a.patient_id, a.discharged_at
  from {{ source('serving_inpatient', 'admission') }} a
  where a.status <> 'cancelled'
),
idx as not materialized (
  select a.encounter_id, a.patient_id, a.facility_id, a.admission_type, a.admitted_at, a.discharged_at,
         a.discharge_disposition, p.birth_date, p.sex
  from {{ source('serving_inpatient', 'admission') }} a
  join {{ source('serving_core', 'patient') }} p on p.patient_id = a.patient_id
  where a.status <> 'cancelled' and a.discharged_at is not null
    and coalesce(a.discharge_disposition, '') not in ('deceased', 'transferred')
),
{{ readmission_feature_ctes('idx', 'history', 'serving', 'not materialized') }}
select i.encounter_id,
       i.patient_id,
       i.facility_id,
{{ readmission_feature_columns() }}
from idx i
{{ readmission_feature_joins() }}
