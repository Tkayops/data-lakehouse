-- The research model holds no direct identifiers and no free text: no column with such a name, and no source
-- value that is a warehouse patient or encounter ID.
select table_name || '.' || column_name as problem
from information_schema.columns
where table_schema = '{{ ref("person").schema }}'
  and column_name ~ '(patient_id|encounter_id|given_name|family_name|national_id|phone|email|address|note|summary|advice|conclusion)'
union all
select 'person_source_value is a patient ID' from {{ ref('person') }} o
 join {{ source('omop_core', 'patient') }} p on p.patient_id = o.person_source_value
union all
select 'condition_source_value is sensitive: ' || condition_source_value from {{ ref('condition_occurrence') }}
 where condition_source_value ~ '{{ var("ml_sensitive_icd10") }}'
