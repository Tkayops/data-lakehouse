-- Features stay in range, and nothing looks past discharge: a prior stay always ends before this one starts.
select stay_key
from {{ ref('readmission_features') }}
where age_years not between 0 and 90
   or length_of_stay_days < 0
   or days_since_last_discharge < 0
   or (prior_admissions_365d = 0) <> (days_since_last_discharge is null)
   or discharge_month > date_trunc('month', built_at)::date
