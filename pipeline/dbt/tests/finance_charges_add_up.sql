-- Every itemised invoice adds up exactly to its total.
select i.invoice_id, i.total, sum(c.amount) as lines_total
from {{ ref('finance__invoice') }} i
join {{ ref('finance__charge_item') }} c on c.invoice_id = i.invoice_id
group by i.invoice_id, i.total
having sum(c.amount) <> i.total
