-- The member number lands sealed (migration 024) and is stored encrypted (022); dbt connects with hdw.column_key.
select c.coverage_no as coverage_id, pi.patient_id, c.payer_code as payer_org, c.plan as plan_name,
       governance.sealed_to_protected(c.member_no) as member_number, c.start_date, c.end_date, c.status,
       c.coverage_type, c.annual_limit, c.annual_premium
from {{ source('billing', 'coverages') }} c
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = c.patient_no
