-- Claims, denials and money per payer and month of submission.
with paid as (
  select claim_id, sum(amount) as paid from {{ source('live_claims', 'remittance') }} group by claim_id
)
select date_trunc('month', c.submitted_at)::date as month, c.payer_org, o.name as payer_name,
       {{ suppress('count(*)') }} as claims,
       {{ suppress("count(*) filter (where c.status = 'denied')") }} as claims_denied,
       -- Rate from unsuppressed counts; hidden when the payer had fewer than 5 claims that month.
       case when count(*) >= 5 then round(100.0 * count(*) filter (where c.status = 'denied') / count(*), 1) end as denial_rate_pct,
       sum(c.total_billed) as billed,
       sum(c.total_approved) as approved,
       coalesce(sum(p.paid), 0) as paid
from {{ source('live_claims', 'claim') }} c
join {{ source('live_core', 'organization') }} o on o.org_id = c.payer_org
left join paid p on p.claim_id = c.claim_id
group by 1, 2, 3
