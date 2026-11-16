select d.document_no as document_id, d.report_no as report_id, r.patient_id, d.doc_type, d.content_type,
       d.storage_uri, d.sha256, d.size_bytes, d.ocr_status, d.created_at
from {{ source('lis', 'documents') }} d
join {{ ref('diagnostics__diagnostic_report') }} r on r.report_id = d.report_no
