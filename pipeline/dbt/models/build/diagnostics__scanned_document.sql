-- Scanned paper with its OCR text (migration 026). Below var('ocr_review_below') confidence a document waits for a
-- person (scripts/review-scan.sh): a correction replaces the text, a rejection withholds it; the original is kept.
select d.document_id, pi.patient_id, d.facility_id, d.document_type, d.received_at, d.content_type, d.size_bytes,
       d.page_count, d.sha256, d.storage_uri,
       case r.decision when 'rejected' then null when 'corrected' then r.corrected_text else d.ocr_text end as ocr_text,
       d.ocr_confidence,
       case when r.decision = 'rejected' then 'rejected'
            when r.decision is not null then 'reviewed'
            when d.ocr_confidence < {{ var('ocr_review_below') }} then 'needs_review'
            else 'auto' end as review_status,
       r.reviewed_at, d.confidentiality::char(1) as confidentiality, {{ tag_array('d.sensitivity') }} as sensitivity
from {{ source('ocr', 'scanned_documents') }} d
join {{ ref('core__patient_identifier') }} pi on pi.source_system = 'ehr' and pi.source_patient_id = d.patient_no
left join {{ source('ocr', 'reviews') }} r on r.document_id = d.document_id
