-- No table in the ML zone may carry a direct identifier, an exact date or free text.
-- depends_on: {{ ref('readmission_features') }}
-- depends_on: {{ ref('readmission_cohort_flow') }}
select table_name, column_name
from information_schema.columns
where table_schema = 'ml'
  and column_name in ('patient_id', 'encounter_id', 'given_name', 'family_name', 'national_id', 'birth_date',
                      'phone', 'email', 'address_line', 'city', 'note', 'source_patient_id', 'member_number',
                      'admitted_at', 'discharged_at', 'scheduled_at', 'observed_at', 'icd10_code')
