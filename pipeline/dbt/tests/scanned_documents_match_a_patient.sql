-- A scan whose metadata names a patient number no source system knows is not published: flag it (a typo on the
-- metadata file, or a patient not yet registered). Warns rather than blocks the publish.
{{ config(severity='warn') }}
select d.document_id, d.patient_no
from {{ source('ocr', 'scanned_documents') }} d
where not exists (select 1 from {{ ref('core__patient_identifier') }} pi
                   where pi.source_system = 'ehr' and pi.source_patient_id = d.patient_no)
