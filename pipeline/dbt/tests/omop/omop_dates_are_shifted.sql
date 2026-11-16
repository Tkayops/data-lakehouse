-- Dates are shifted per patient: at most 2% of stays may keep their real admission date (a shift of 0 days
-- happens for 1 patient in 367), and every stay of one patient moves by the same number of days.
with s as (
  select a.encounter_id, a.patient_id, v.visit_start_date - a.admitted_at::date as moved
  from {{ ref('visit_occurrence') }} v
  join {{ source('omop_inpatient', 'admission') }} a
    on ('x' || substr(md5(governance.stay_key(a.encounter_id)), 1, 15))::bit(60)::bigint = v.visit_occurrence_id
)
select 'too many real dates' from s having count(*) filter (where moved = 0) > 0.02 * count(*)
union all
select 'shift differs within patient ' || patient_id from s group by patient_id having count(distinct moved) > 1
