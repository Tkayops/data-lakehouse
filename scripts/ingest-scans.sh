#!/bin/sh
# Puts scanned paper into the OCR inbox (bucket hdw-documents). Each file (PDF, PNG, JPEG or TIFF) needs a metadata
# file beside it, <file>.json:
#   {"patient_no": "MRN000123", "facility_id": "F001", "document_type": "referral_letter",
#    "confidentiality": "N", "sensitivity": [], "received_at": "2026-11-18T09:00:00Z"}     (the last three optional)
# document_type: lab_report, imaging_report, referral_letter, discharge_letter, consent_form or other.
# The OCR worker (service ocr, profile pipeline) picks them up within 30 seconds.
#
#   scripts/ingest-scans.sh DIR
set -eu
cd "$(dirname "$0")/.."
dir=$(cd "${1:?usage: scripts/ingest-scans.sh DIR}" && pwd)
docker compose --profile core --profile pipeline run --rm --no-deps -T -v "$dir:/in:ro" --entrypoint python ocr review.py ingest /in 2>/dev/null
