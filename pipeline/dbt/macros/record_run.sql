{# on-run-end hooks that feed the pipeline dashboard (migration 046). They only write counts and rule names. #}
{% macro _q(v) %}{{ 'null' if v is none else "'" ~ (v | string | replace("'", "''")) ~ "'" }}{% endmacro %}

{# Recording is skipped when migration 046 is not applied (or var record_validation is false), so it can never break a run. #}
{% macro _recording_on() %}
  {{ return(var('record_validation', true) and adapter.get_relation(database=target.database, schema='audit', identifier='validation_result') is not none) }}
{% endmacro %}

{# Runs BEFORE publish_if_clean: one row per test and per built model, the build row counts, and live counts before publishing. #}
{% macro record_run(results) %}
  {% if not execute or not _recording_on() %}{{ return('select 1') }}{% endif %}
  {% set rows = [] %}
    {% for r in results %}
    {% if r.node.resource_type == 'test' %}
      {% set attached = r.node.attached_node.split('.')[-1] if r.node.attached_node else none %}
      {% set st = 'warn' if r.status == 'warn' else r.status %}
      {% do rows.append("('rule'," ~ _q(r.node.name) ~ "," ~ _q(r.node.test_metadata.name if r.node.test_metadata else 'custom') ~ ","
                        ~ _q(attached) ~ "," ~ _q(st) ~ "," ~ ((r.failures or 0) | int) ~ "," ~ _q((r.message or '')[:300]) ~ ","
                        ~ _q(r.node.config.severity | lower) ~ "," ~ _q(r.node.column_name) ~ ")") %}
    {% elif r.node.resource_type == 'model' %}
      {% do rows.append("('build'," ~ _q(r.node.name) ~ ",null," ~ _q(r.node.name) ~ "," ~ _q(r.status) ~ ",0," ~ _q((r.message or '')[:300]) ~ ",null,null)") %}
    {% endif %}
  {% endfor %}
  {% if rows | length == 0 %}{{ return('select 1') }}{% endif %}
  {% set has_held = adapter.get_relation(database=target.database, schema='build', identifier='simbis__held_back') is not none %}
  {% set built_ok = [] %}{% for r in results if r.node.resource_type == 'model' and r.status == 'success' %}{% do built_ok.append(r.node.name) %}{% endfor %}
  {% set counts = [] %}
  {% for t in var('publish_order') if (t | replace('.', '__')) in built_ok %}
    {% do counts.append("select " ~ _q(t) ~ "::text, (select count(*) from build." ~ (t | replace('.', '__')) ~ "), (select count(*) from " ~ t ~ ")") %}
  {% endfor %}
  {% set sql %}
    insert into audit.validation_result (invocation_id, kind, rule, rule_type, target, status, failing_rows, message, severity, column_name)
    select '{{ invocation_id }}', * from (values {{ rows | join(',\n') }}) v(kind, rule, rule_type, target, status, failing_rows, message, severity, column_name);
    {% if has_held %}
    insert into audit.validation_result (invocation_id, kind, rule, rule_type, target, status, failing_rows, message)
    select '{{ invocation_id }}', 'held_back', reason, null, 'simbis', 'info', source_rows, null from build.simbis__held_back;
    {% endif %}
    {% if counts %}
    insert into audit.table_count (invocation_id, table_name, build_rows, live_rows)
    select '{{ invocation_id }}', t, b, l from ({{ counts | join(' union all ') }}) c(t, b, l);
    {% endif %}
  {% endset %}
  {{ return("do $rec$ begin " ~ sql ~ " exception when others then raise warning 'pipeline dashboard: not recorded (%)', sqlerrm; end $rec$") }}
{% endmacro %}

{# Runs AFTER publish_if_clean: refresh the live counts and mark which tables were published (live now equals build). #}
{% macro record_published() %}
  {% if not execute or not _recording_on() %}{{ return('select 1') }}{% endif %}
  {% set sql %}
    {% for t in var('publish_order') %}
    update audit.table_count set live_rows = (select count(*) from {{ t }}),
           published = (build_rows = (select count(*) from {{ t }}))
     where invocation_id = '{{ invocation_id }}' and table_name = '{{ t }}';
    {% endfor %}
    {% if adapter.get_relation(database=target.database, schema='audit', identifier='hb_summary') is not none %}
    refresh materialized view audit.hb_summary;
    refresh materialized view audit.hb_lab_value;
    refresh materialized view audit.hb_lab_test;
    refresh materialized view audit.hb_lab_month;
    refresh materialized view audit.hb_other;
    {% endif %}
  {% endset %}
  {{ return("do $rec$ begin " ~ sql ~ " exception when others then raise warning 'pipeline dashboard: not recorded (%)', sqlerrm; end $rec$") }}
{% endmacro %}
