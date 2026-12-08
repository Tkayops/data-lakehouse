-- TEMPORARY (migration 045): what the SIMBIS build held back or placed on a placeholder, so nothing is lost silently.
-- One row per reason: how many source rows, and up to five example keys to look up in staging. Not published
-- (it is not in publish_order); read it in build after a run:  select * from build.simbis__held_back;
with lab as (
  select result_id as k from {{ source('simbis', 'lab_results') }} where interpretation is null
), bills as (
  select iv.invoice_id as k
  from {{ source('simbis', 'invoices') }} iv
  left join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'simbis' and pi.source_patient_id = iv.patientcode
  where pi.patient_id is null
), orders as (
  select o.order_id as k
  from (select order_id, encounter_id from {{ source('simbis', 'lab_orders') }}
        union all
        select order_id, encounter_id from {{ source('simbis', 'radiology_orders') }}) o
  left join {{ ref('core__encounter') }} e on e.encounter_id = o.encounter_id
  where e.encounter_id is null
), unknown_place as (
  select visitcode as k from {{ source('simbis', 'visits') }} where facility_id = 'SMB-UNKNOWN'
)
select 'held back: lab result with no interpretation (no number in a reference range, no known text result)'::text as reason,
       count(*) as source_rows, (array_agg(k order by k))[1:5] as example_keys from lab
union all
select 'held back: bill whose patient code is not in the identity register', count(*), (array_agg(k order by k))[1:5] from bills
union all
select 'held back: lab/radiology order whose visit is not an encounter (so no facility)', count(*), (array_agg(k order by k))[1:5] from orders
union all
select 'kept, on placeholder SMB-UNKNOWN: visit whose location could not be worked out', count(*), (array_agg(k order by k))[1:5] from unknown_place
