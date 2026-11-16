{% snapshot patient_history %}
{{ config(target_schema='history', unique_key='patient_id', strategy='check', check_cols='all') }}
select * from {{ ref('core__patient') }}
{% endsnapshot %}
