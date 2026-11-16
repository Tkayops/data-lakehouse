-- Premiums and benefits per insurer, type of cover and plan, per year. Groups of fewer than 5 members are suppressed.
select b.benefit_year, b.payer_org, o.name as payer_name, cv.coverage_type, cv.plan_name,
       {{ suppress('count(*)') }} as members,
       case when count(*) >= 5 then sum(b.premium_due) end as premiums_due,
       case when count(*) >= 5 then sum(b.premium_paid) end as premiums_paid,
       case when count(*) >= 5 then sum(b.benefits_used) end as benefits_used,
       case when count(*) >= 5 then sum(b.benefits_remaining) end as benefits_remaining,
       case when count(*) >= 5 then round(100.0 * sum(b.benefits_used) / nullif(sum(b.annual_limit), 0), 1) end as limit_used_pct
from {{ source('live_claims', 'benefit_balance') }} b
join {{ source('live_claims', 'coverage') }} cv on cv.coverage_id = b.coverage_id
join {{ source('live_core', 'organization') }} o on o.org_id = b.payer_org
group by b.benefit_year, b.payer_org, o.name, cv.coverage_type, cv.plan_name
