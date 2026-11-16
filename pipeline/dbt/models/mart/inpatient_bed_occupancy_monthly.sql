-- Bed occupancy per ward and month: patient-days in the month against beds available. Admissions under 5 are suppressed.
with months as (
  select generate_series(date '2024-01-01', date_trunc('month', current_date)::date, interval '1 month')::date as month
), stays as (
  select m.month, a.facility_id, a.ward, a.encounter_id,
         extract(epoch from least(coalesce(a.discharged_at, now()), m.month + interval '1 month')
                            - greatest(a.admitted_at, m.month::timestamptz)) / 86400.0 as days
  from months m
  join {{ source('live_inpatient', 'admission') }} a
    on a.admitted_at < m.month + interval '1 month' and coalesce(a.discharged_at, now()) > m.month
  where a.status <> 'cancelled'
)
select s.month, s.facility_id, s.ward, w.beds,
       {{ suppress('count(distinct s.encounter_id)') }} as patients,
       case when count(distinct s.encounter_id) >= 5 then round(sum(s.days)::numeric, 1) end as patient_days,
       case when count(distinct s.encounter_id) >= 5 and w.beds > 0
            then round((100 * sum(s.days) / (w.beds * extract(day from s.month + interval '1 month' - interval '1 day')))::numeric, 1) end
         as occupancy_pct
from stays s
join {{ source('live_operations', 'ward') }} w on w.facility_id = s.facility_id and w.ward = s.ward
group by s.month, s.facility_id, s.ward, w.beds
