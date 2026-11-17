-- Every concept the research model fills in (not 0) is a valid standard concept in the loaded vocabularies.
-- Passes trivially while no vocabulary is loaded.
with used as (
  select 'condition' as what, condition_concept_id as concept_id from {{ ref('condition_occurrence') }}
  union all select 'measurement', measurement_concept_id from {{ ref('measurement') }}
  union all select 'unit', unit_concept_id from {{ ref('measurement') }}
)
select u.what, u.concept_id
from used u
left join {{ source('omop_vocab', 'concept') }} c on c.concept_id = u.concept_id
where u.concept_id <> 0 and (c.concept_id is null or c.standard_concept is distinct from 'S' or c.invalid_reason is not null)
