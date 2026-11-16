-- Tests and scans per facility, test and month: volumes, cancellations, abnormal results and turnaround time.
-- Tests with a sensitivity label (for example HIV viral load) are left out. Groups of fewer than 5 orders are suppressed.
with o as (
  select date_trunc('month', s.ordered_at)::date as month, s.facility_id, t.category, s.test_code, t.display as test_name,
         s.order_id, s.status, s.ordered_at, r.issued_at,
         exists (select 1 from {{ source('live_diagnostics', 'lab_result') }} l
                  where l.order_id = s.order_id and l.interpretation in ('H', 'L', 'POS')) as abnormal
  from {{ source('live_diagnostics', 'service_request') }} s
  join {{ source('live_diagnostics', 'test_definition') }} t on t.test_code = s.test_code
  left join {{ source('live_diagnostics', 'diagnostic_report') }} r on r.order_id = s.order_id
  where cardinality(s.sensitivity) = 0
)
select month, facility_id, category, test_code, test_name,
       {{ suppress('count(*)') }} as orders,
       {{ suppress("count(*) filter (where status = 'cancelled')") }} as cancelled,
       case when count(*) filter (where status = 'completed' and category = 'laboratory') >= 5
            then round(100.0 * count(*) filter (where abnormal) / count(*) filter (where status = 'completed'), 1) end as abnormal_pct,
       case when count(issued_at) >= 5
            then round((percentile_cont(0.5) within group (order by extract(epoch from issued_at - ordered_at) / 3600.0))::numeric, 1) end
         as median_turnaround_hours
from o
group by month, facility_id, category, test_code, test_name
