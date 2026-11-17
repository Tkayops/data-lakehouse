{# The 30-day readmission features, shared by training (models/ml/readmission_features) and serving
   (models/serving/readmission_features_live), so the model always sees features computed the same way.

   readmission_feature_ctes(idx, history, src, cte) emits the CTEs dx, vitals, prior_stays, prior_visits:
     idx      CTE of index stays: encounter_id, patient_id, admitted_at, discharged_at (one row per stay to score)
     history  CTE of stays counted as earlier admissions: encounter_id, patient_id, discharged_at
     src      prefix of the sources: 'ml' (ml_inpatient, ml_outpatient) or 'serving'
     cte      '' or 'not materialized' (serving: so a lookup of one stay computes one stay)
   readmission_feature_columns() is the feature list, reading i (idx), ag (age), dx, vt, ps, pv. #}

{% macro readmission_feature_ctes(idx, history, src, cte='') %}
dx as {{ cte }} (
  select d.encounter_id,
         count(*) as n_diagnoses,
         bool_or(d.icd10_code ~ '^E1[0-4]') as dx_diabetes,
         bool_or(d.icd10_code ~ '^I50') as dx_heart_failure,
         bool_or(d.icd10_code ~ '^I1[0-5]') as dx_hypertension,
         bool_or(d.icd10_code ~ '^J4[0-7]') as dx_chronic_lung,
         bool_or(d.icd10_code ~ '^J1[2-8]') as dx_pneumonia,
         bool_or(d.icd10_code ~ '^A1[5-9]') as dx_tuberculosis,
         bool_or(d.icd10_code ~ '^B5[0-4]') as dx_malaria,
         bool_or(d.icd10_code ~ '^S72') as dx_hip_fracture
  from {{ source(src ~ '_inpatient', 'diagnosis') }} d
  join {{ idx }} i on i.encounter_id = d.encounter_id
  where d.recorded_at <= i.discharged_at
    and d.icd10_code !~ '{{ var("ml_sensitive_icd10") }}'
  group by d.encounter_id
),
vitals as {{ cte }} (
  select o.encounter_id,
         (array_agg(o.value_num order by o.observed_at desc) filter (where o.loinc_code = '8480-6'))[1] as last_systolic_bp,
         (array_agg(o.value_num order by o.observed_at desc) filter (where o.loinc_code = '8867-4'))[1] as last_heart_rate,
         (array_agg(o.value_num order by o.observed_at desc) filter (where o.loinc_code = '59408-5'))[1] as last_spo2,
         (array_agg(o.value_num order by o.observed_at desc) filter (where o.loinc_code = '8310-5'))[1] as last_temperature_c
  from {{ source(src ~ '_inpatient', 'observation') }} o
  join {{ idx }} i on i.encounter_id = o.encounter_id
  where o.observed_at <= i.discharged_at
  group by o.encounter_id
),
prior_stays as {{ cte }} (
  select i.encounter_id,
         count(*) as prior_admissions_365d,
         round(min(extract(epoch from i.admitted_at - p.discharged_at) / 86400.0)::numeric, 1) as days_since_last_discharge
  from {{ idx }} i
  join {{ history }} p on p.patient_id = i.patient_id and p.encounter_id <> i.encounter_id
                 and p.discharged_at < i.admitted_at and p.discharged_at >= i.admitted_at - interval '365 days'
  group by i.encounter_id
),
prior_visits as {{ cte }} (
  select i.encounter_id,
         count(*) filter (where v.status in ('arrived', 'finished') and v.scheduled_at >= i.admitted_at - interval '180 days') as prior_visits_180d,
         count(*) filter (where v.status = 'no-show') as prior_no_shows_365d
  from {{ idx }} i
  join {{ source(src ~ '_outpatient', 'visit') }} v
    on v.patient_id = i.patient_id and v.scheduled_at < i.admitted_at and v.scheduled_at >= i.admitted_at - interval '365 days'
   and v.confidentiality = 'N' and cardinality(v.sensitivity) = 0
  group by i.encounter_id
)
{% endmacro %}

{% macro readmission_feature_columns() %}
       ag.age_years,
       case when ag.age_years is null then 'unknown' when ag.age_years < 18 then '0-17' when ag.age_years < 40 then '18-39'
            when ag.age_years < 65 then '40-64' when ag.age_years < 80 then '65-79' else '80+' end as age_band,
       coalesce(i.sex, 'unknown') as sex,
       i.admission_type,
       coalesce(i.discharge_disposition, 'unknown') as discharge_disposition,
       round((extract(epoch from i.discharged_at - i.admitted_at) / 86400.0)::numeric, 2) as length_of_stay_days,
       coalesce(dx.n_diagnoses, 0) as n_diagnoses,
       coalesce(dx.dx_diabetes, false) as dx_diabetes,
       coalesce(dx.dx_heart_failure, false) as dx_heart_failure,
       coalesce(dx.dx_hypertension, false) as dx_hypertension,
       coalesce(dx.dx_chronic_lung, false) as dx_chronic_lung,
       coalesce(dx.dx_pneumonia, false) as dx_pneumonia,
       coalesce(dx.dx_tuberculosis, false) as dx_tuberculosis,
       coalesce(dx.dx_malaria, false) as dx_malaria,
       coalesce(dx.dx_hip_fracture, false) as dx_hip_fracture,
       vt.last_systolic_bp, vt.last_heart_rate, vt.last_spo2, vt.last_temperature_c,
       coalesce(ps.prior_admissions_365d, 0) as prior_admissions_365d,
       ps.days_since_last_discharge,
       coalesce(pv.prior_visits_180d, 0) as prior_visits_180d,
       coalesce(pv.prior_no_shows_365d, 0) as prior_no_shows_365d
{% endmacro %}

{% macro readmission_feature_joins() %}
cross join lateral (select least(extract(year from age(i.admitted_at::date, i.birth_date))::int, 90) as age_years) ag
left join dx on dx.encounter_id = i.encounter_id
left join vitals vt on vt.encounter_id = i.encounter_id
left join prior_stays ps on ps.encounter_id = i.encounter_id
left join prior_visits pv on pv.encounter_id = i.encounter_id
{% endmacro %}
