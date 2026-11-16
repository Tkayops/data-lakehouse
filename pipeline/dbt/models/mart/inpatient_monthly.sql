-- Admissions, length of stay and 30-day readmissions per facility and month. Counts under 5 are suppressed.
with adm as (
  select a.facility_id, a.patient_id, a.admitted_at, a.discharged_at,
         date_trunc('month', a.admitted_at)::date as month,
         extract(epoch from (a.discharged_at - a.admitted_at)) / 86400.0 as los_days,
         exists (select 1 from {{ source('live_inpatient', 'admission') }} p
                  where p.patient_id = a.patient_id and p.discharged_at < a.admitted_at
                    and p.discharged_at >= a.admitted_at - interval '30 days') as is_readmission
  from {{ source('live_inpatient', 'admission') }} a
  where a.status <> 'cancelled'
)
select month, facility_id,
       {{ suppress('count(*)') }} as admissions,
       {{ suppress('count(discharged_at)') }} as discharges,
       round(avg(los_days)::numeric, 2) as avg_length_of_stay_days,
       {{ suppress('count(*) filter (where is_readmission)') }} as readmissions_30d,
       -- Rates use unsuppressed counts, and are themselves hidden when the group is under 5.
       case when count(*) >= 5 then round(100.0 * count(*) filter (where is_readmission) / count(*), 1) end as readmission_rate_pct
from adm
group by month, facility_id
