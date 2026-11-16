{# on-run-end hook. Publishes build.* to the live tables only if every node in this run succeeded
   and every table in publish_order was rebuilt. Otherwise the live data stays as it was. #}
{% macro publish_if_clean(results) %}
  {% if not execute %}{{ return('select 1') }}{% endif %}
  {% set built = [] %}
  {% set failed = [] %}
  {% set wanted = [] %}{% for t in var('publish_order') %}{% do wanted.append(t | replace('.', '__')) %}{% endfor %}
  {% set in_run = [] %}
  {% for r in results %}
    {% if r.status in ['error', 'fail', 'runtime error'] %}{% do failed.append(r.node.name) %}{% endif %}
    {% if r.node.resource_type in ['model', 'seed'] and r.status == 'success' %}{% do built.append(r.node.name) %}{% endif %}
    {% if r.node.name in wanted %}{% do in_run.append(r.node.name) %}{% endif %}
  {% endfor %}
  {% if in_run | length == 0 %}
    {{ log('No warehouse tables in this run (for example the ML zone): nothing to publish.', info=True) }}
    {{ return('select 1') }}
  {% endif %}
  {% if failed | length > 0 %}
    {{ log('PUBLISH SKIPPED: ' ~ failed | length ~ ' failing nodes (' ~ failed[:5] | join(', ') ~ '). Live tables unchanged.', info=True) }}
    {{ return('select 1') }}
  {% endif %}
  {% for t in var('publish_order') %}
    {% if t | replace('.', '__') not in built %}
      {{ log('PUBLISH SKIPPED: ' ~ t ~ ' was not rebuilt in this run.', info=True) }}
      {{ return('select 1') }}
    {% endif %}
  {% endfor %}
  {{ log('Publishing ' ~ var('publish_order') | length ~ ' tables in one transaction.', info=True) }}
  {{ return(publish_sql()) }}
{% endmacro %}

{% macro publish_sql() %}
  {% set order = var('publish_order') %}
  {% set names = [] %}
  {% for t in order %}{% do names.append(t) %}{% do names.append('build.' ~ (t | replace('.', '__'))) %}{% endfor %}
  {% set cols_q %}
    select table_schema || '.' || table_name, string_agg(column_name, ',' order by ordinal_position)
      from information_schema.columns
     where table_schema || '.' || table_name in ('{{ names | join("','") }}')
     group by 1
  {% endset %}
  {% set pk_q %}
    select n.nspname || '.' || c.relname, string_agg(a.attname, ',' order by k.ord)
      from pg_index i
      join pg_class c on c.oid = i.indrelid
      join pg_namespace n on n.oid = c.relnamespace
      cross join lateral unnest(i.indkey) with ordinality k(attnum, ord)
      join pg_attribute a on a.attrelid = c.oid and a.attnum = k.attnum
     where i.indisprimary and n.nspname || '.' || c.relname in ('{{ order | join("','") }}')
     group by 1
  {% endset %}
  {% set cols = {} %}{% for r in run_query(cols_q).rows %}{% do cols.update({r[0]: r[1].split(',')}) %}{% endfor %}
  {% set pks = {} %}{% for r in run_query(pk_q).rows %}{% do pks.update({r[0]: r[1].split(',')}) %}{% endfor %}

  {% set sql %}
  begin;
  {% for t in order %}
    {%- set b = 'build.' ~ (t | replace('.', '__')) -%}
    {%- set common = [] -%}{%- for c in cols[t] if c in cols[b] and c != 'loaded_at' -%}{%- do common.append(c) -%}{%- endfor -%}
    {%- set pk = pks[t] -%}
    {%- set rest = [] -%}{%- for c in common if c not in pk -%}{%- do rest.append(c) -%}{%- endfor %}
  insert into {{ t }} as t ({{ common | join(', ') }})
  select {{ common | join(', ') }} from {{ b }}
  on conflict ({{ pk | join(', ') }}) do
    {%- if rest | length == 0 %} nothing;
    {%- else %} update set
      {% for c in rest %}{{ c }} = excluded.{{ c }}{{ ', ' if not loop.last }}{% endfor %}{{ ', loaded_at = now()' if 'loaded_at' in cols[t] }}
    where ({% for c in rest %}t.{{ c }}{{ ', ' if not loop.last }}{% endfor %})
          is distinct from ({% for c in rest %}excluded.{{ c }}{{ ', ' if not loop.last }}{% endfor %});
    {%- endif %}
  {% endfor %}
  {% for t in order | reverse %}
    {%- set b = 'build.' ~ (t | replace('.', '__')) %}
  delete from {{ t }} t where not exists (
    select 1 from {{ b }} s where {% for c in pks[t] %}s.{{ c }} = t.{{ c }}{{ ' and ' if not loop.last }}{% endfor %});
  {% endfor %}
  insert into audit.provenance (activity, agent, targets, details)
  select 'publish', 'dbt', jsonb_object_agg(tbl, n), jsonb_build_object('invocation_id', '{{ invocation_id }}')
    from (values {% for t in order %}('{{ t }}', (select count(*) from {{ t }})){{ ', ' if not loop.last }}{% endfor %}) v(tbl, n);
  select governance.refresh_catalog();
  commit;
  {% endset %}
  {{ return(sql) }}
{% endmacro %}
