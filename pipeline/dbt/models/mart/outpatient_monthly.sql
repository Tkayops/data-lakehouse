-- Scheduled visits, completed visits and no-shows per facility, department and month.
select date_trunc('month', scheduled_at)::date as month, facility_id, department,
       {{ suppress('count(*)') }} as visits_scheduled,
       {{ suppress("count(*) filter (where status = 'finished')") }} as visits_completed,
       {{ suppress("count(*) filter (where status = 'no-show')") }} as no_shows,
       {{ suppress("count(*) filter (where status in ('finished', 'no-show'))") }} as visits_due,
       -- Rate from unsuppressed counts; hidden when fewer than 5 visits were due.
       case when count(*) filter (where status in ('finished', 'no-show')) >= 5
            then round(100.0 * count(*) filter (where status = 'no-show')
                       / count(*) filter (where status in ('finished', 'no-show')), 1) end as no_show_rate_pct
from {{ source('live_outpatient', 'visit') }}
group by 1, 2, 3
