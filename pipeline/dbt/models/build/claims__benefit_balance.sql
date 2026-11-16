-- One row per coverage and calendar year the coverage was active: premiums due and paid, benefits used (the amount
-- insurers approved on claims submitted that year) and benefits left under the annual limit.
with years as (
  select c.coverage_id, c.patient_id, c.payer_org, c.annual_limit, c.annual_premium, y::smallint as benefit_year
  from {{ ref('claims__coverage') }} c
  cross join generate_series(2024, extract(year from current_date)::int) y
  where c.annual_limit is not null
    and c.start_date <= make_date(y, 12, 31)
    and (c.end_date is null or c.end_date >= make_date(y, 1, 1))
), paid as (
  select coverage_id, period_year as benefit_year, sum(amount) as premium_paid
  from {{ ref('claims__premium_payment') }} group by 1, 2
), used as (
  select coverage_id, extract(year from submitted_at)::smallint as benefit_year, sum(coalesce(total_approved, 0)) as benefits_used
  from {{ ref('claims__claim') }}
  where coverage_id is not null and status in ('approved', 'partial', 'paid')
  group by 1, 2
)
select y.coverage_id, y.benefit_year, y.patient_id, y.payer_org, y.annual_limit,
       coalesce(y.annual_premium, 0) as premium_due,
       coalesce(p.premium_paid, 0) as premium_paid,
       coalesce(u.benefits_used, 0) as benefits_used,
       greatest(y.annual_limit - coalesce(u.benefits_used, 0), 0) as benefits_remaining
from years y
left join paid p on p.coverage_id = y.coverage_id and p.benefit_year = y.benefit_year
left join used u on u.coverage_id = y.coverage_id and u.benefit_year = y.benefit_year
