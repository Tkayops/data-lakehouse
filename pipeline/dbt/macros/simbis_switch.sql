{#
  TEMPORARY SIMBIS switch (migration 045, docs/simbis-temporary.md).
  Every source('simbis', ...) reads through governance.simbis_enabled(): while the switch is off the source reads as
  empty, so the build (and then live/mart) carries no SIMBIS rows. The check runs in the database at build time, so
  flipping the switch needs no code change: scripts/simbis-temp.sh on|off|revert.
  Other sources are untouched. Lineage and docs still see the real relation (builtins.source).
#}
{% macro source(source_name, table_name) %}
  {%- set rel = builtins.source(source_name, table_name) -%}
  {%- if source_name == 'simbis' and execute -%}
    (select * from {{ rel }} where governance.simbis_enabled())
  {%- else -%}
    {{ rel }}
  {%- endif -%}
{% endmacro %}
