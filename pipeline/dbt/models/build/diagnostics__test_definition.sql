select test_code, display, category, panel_code, unit, ref_low, ref_high, result_kind, section,
       nullif(sensitive_tag, '') as sensitive_tag
from {{ source('lis', 'tests') }}
union all
-- SIMBIS tests (036, completed by 045). The catalogue (lab_tests) gives the lab department, which is not the
-- warehouse's category vocabulary: category is 'laboratory', the department stays as the section. Tests that results
-- and radiology use but the catalogue lacks (on the server the catalogue is empty) are added from the result rows,
-- named by the item name SIMBIS recorded, so every order and result points at a test.
select test_code, display, category, panel_code, unit, ref_low, ref_high, result_kind, section, sensitive_tag
from (
  select distinct on (test_code) test_code, display, category, panel_code, unit, ref_low, ref_high, result_kind, section,
         sensitive_tag
  from (
    select test_code, coalesce(display, test_code) as display, 'laboratory'::text as category, panel_code, unit,
           ref_low, ref_high, case when unit is not null or ref_low is not null or ref_high is not null
                                   then 'numeric' else 'narrative' end as result_kind,
           coalesce(section, 'laboratory') as section, sensitive_tag, 1 as pick
    from {{ source('simbis', 'test_definitions') }}
    union all
    select 'SMB-' || itemcode, coalesce(max(nullif(trim(itemname), '')), 'SMB-' || itemcode), 'laboratory', null::text,
           max(nullif(trim(unit), '')), null::numeric, null::numeric,
           case when bool_or(resultvalue ~ '^\s*-?[0-9]+(\.[0-9]+)?\s*$') then 'numeric' else 'narrative' end,
           'laboratory', (governance.sensitivity_labels('lab-name', max(itemname)))[1], 2
    from {{ source('simbis', 'resultentry_lab') }} where itemcode is not null group by itemcode
    union all
    select 'SMB-' || itemcode, coalesce(max(nullif(trim(itemname), '')), 'SMB-' || itemcode), 'imaging', null::text,
           null::text, null::numeric, null::numeric, 'narrative', 'imaging', null::text, 3
    from {{ source('simbis', 'resultentry_radiology') }} where itemcode is not null group by itemcode
  ) c
  order by test_code, pick
) s
