-- Pre-authorisation requests and decisions per insurer and quarter. Groups of fewer than 5 requests are suppressed.
select date_trunc('quarter', p.requested_at)::date as quarter, p.payer_org, o.name as payer_name,
       {{ suppress('count(*)') }} as requests,
       {{ suppress("count(*) filter (where p.status = 'approved')") }} as approved,
       {{ suppress("count(*) filter (where p.status = 'partially_approved')") }} as partially_approved,
       {{ suppress("count(*) filter (where p.status = 'denied')") }} as denied,
       {{ suppress("count(*) filter (where p.status = 'pending')") }} as pending,
       case when count(*) >= 5 then round(100.0 * count(*) filter (where p.status in ('approved', 'partially_approved')) / count(*), 1) end as approval_rate_pct,
       case when count(*) >= 5 then sum(p.requested_amount) end as requested_amount,
       case when count(*) >= 5 then sum(p.approved_amount) end as approved_amount
from {{ source('live_claims', 'preauthorization') }} p
join {{ source('live_core', 'organization') }} o on o.org_id = p.payer_org
group by 1, 2, 3
