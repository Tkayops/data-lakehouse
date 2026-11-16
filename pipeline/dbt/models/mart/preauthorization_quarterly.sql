-- Pre-authorisation requests and decisions per insurer and quarter. Groups of fewer than 5 requests are suppressed.
select date_trunc('quarter', requested_at)::date as quarter, payer_org,
       {{ suppress('count(*)') }} as requests,
       {{ suppress("count(*) filter (where status = 'approved')") }} as approved,
       {{ suppress("count(*) filter (where status = 'partially_approved')") }} as partially_approved,
       {{ suppress("count(*) filter (where status = 'denied')") }} as denied,
       {{ suppress("count(*) filter (where status = 'pending')") }} as pending,
       case when count(*) >= 5 then round(100.0 * count(*) filter (where status in ('approved', 'partially_approved')) / count(*), 1) end as approval_rate_pct,
       case when count(*) >= 5 then sum(requested_amount) end as requested_amount,
       case when count(*) >= 5 then sum(approved_amount) end as approved_amount
from {{ source('live_claims', 'preauthorization') }}
group by 1, payer_org
