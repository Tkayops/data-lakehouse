-- Revenue, expenses, budget and cash collected per cost centre and month.
with gl as (
  select date_trunc('month', posted_on)::date as month, cost_center,
         sum(credit) filter (where account_code like '4%') as revenue,
         sum(debit) filter (where account_code like '5%') as expenses
  from {{ source('live_finance', 'gl_entry') }} group by 1, 2
), bud as (
  select month, cost_center,
         sum(amount) filter (where account_code like '4%') as budget_revenue,
         sum(amount) filter (where account_code like '5%') as budget_expenses
  from {{ source('live_finance', 'budget') }} group by 1, 2
), cash as (
  select date_trunc('month', p.paid_at)::date as month, i.facility_id as cost_center, sum(p.amount) as collections
  from {{ source('live_finance', 'payment') }} p
  join {{ source('live_finance', 'invoice') }} i on i.invoice_id = p.invoice_id
  group by 1, 2
)
select gl.month, gl.cost_center, gl.revenue, gl.expenses, gl.revenue - gl.expenses as net,
       bud.budget_revenue, bud.budget_expenses, coalesce(cash.collections, 0) as collections
from gl
left join bud using (month, cost_center)
left join cash using (month, cost_center)
