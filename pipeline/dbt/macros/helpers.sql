{# Use the configured schema name as-is (build, mart) instead of dbt's default "<target>_<custom>". #}
{% macro generate_schema_name(custom_schema_name, node) -%}
  {{ custom_schema_name if custom_schema_name is not none else target.schema }}
{%- endmacro %}

{# Comma-separated text to text[]; '' becomes an empty array. #}
{% macro tag_array(col) -%}
  coalesce(string_to_array(nullif(trim({{ col }}), ''), ','), '{}'::text[])
{%- endmacro %}

{# Enterprise patient ID: the same national ID in any source system maps to the same person. #}
{% macro enterprise_id(national_id, system, local_id) -%}
  'P' || substr(md5(coalesce(nullif(trim({{ national_id }}), ''), {{ system }} || ':' || {{ local_id }})), 1, 12)
{%- endmacro %}

{# Small-cell suppression for de-identified aggregates: counts under 5 are hidden. #}
{% macro suppress(expr) -%}
  case when ({{ expr }}) < 5 then null else ({{ expr }}) end
{%- endmacro %}
