{# Use the configured schema name as-is (build, mart) instead of dbt's default "<target>_<custom>". #}
{% macro generate_schema_name(custom_schema_name, node) -%}
  {{ custom_schema_name if custom_schema_name is not none else target.schema }}
{%- endmacro %}

{# Comma-separated text to text[]; '' becomes an empty array. #}
{% macro tag_array(col) -%}
  coalesce(string_to_array(nullif(trim({{ col }}), ''), ','), '{}'::text[])
{%- endmacro %}

{# Retired by the Afya ID (migration 029): kept for reference; mpi.legacy_patient_id computes the same value. #}
{# A national ID as it lands in staging is sealed (migration 024): this opens it, for use inside this build only. #}
{% macro opened(column) -%}
  governance.reveal(governance.sealed_to_protected({{ column }}))
{%- endmacro %}

{% macro enterprise_id(national_id, system, local_id) -%}
  'P' || substr(md5(coalesce(nullif(trim({{ national_id }}), ''), {{ system }} || ':' || {{ local_id }})), 1, 12)
{%- endmacro %}

{# Small-cell suppression for de-identified aggregates: counts under 5 are hidden. #}
{% macro suppress(expr) -%}
  case when ({{ expr }}) < 5 then null else ({{ expr }}) end
{%- endmacro %}

{# A stable positive 60-bit integer from a text key, for OMOP's integer IDs. #}
{% macro omop_id(expr) -%}
  ('x' || substr(md5({{ expr }}), 1, 15))::bit(60)::bigint
{%- endmacro %}

{# Moves a timestamp or date by the patient's research date shift (governance.date_shift_days). #}
{% macro shifted(expr, shift='shift') -%}
  ({{ expr }} + make_interval(days => {{ shift }}))
{%- endmacro %}
