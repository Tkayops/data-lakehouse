#!/bin/sh
# Review of scanned pages the OCR was unsure of (mean word confidence below 80): until a person decides, the document
# is published with review_status needs_review (FHIR DocumentReference docStatus preliminary).
#
#   scripts/review-scan.sh list                        waiting for review
#   scripts/review-scan.sh show SCAN-ID                its OCR text
#   scripts/review-scan.sh fetch SCAN-ID [DIR]         the original scan, to compare (default: current directory)
#   scripts/review-scan.sh approve SCAN-ID             the text is right
#   scripts/review-scan.sh correct SCAN-ID FILE        replace the text with FILE's
#   scripts/review-scan.sh reject SCAN-ID              withhold the text everywhere (the original is kept)
# The reviewer is recorded as $HDW_REVIEWER, or the login name.
set -eu
cd "$(dirname "$0")/.."
reviewer=${HDW_REVIEWER:-$(id -un)}
case "${1:-}" in
  list|show) docker compose --profile core --profile pipeline run --rm --no-deps -T --entrypoint python ocr review.py "$@" 2>/dev/null ;;
  fetch) dir=$(cd "${3:-.}" && pwd); docker compose --profile core --profile pipeline run --rm --no-deps -T -u "$(id -u)" \
           -v "$dir:/out" --entrypoint python ocr review.py fetch "$2" /out 2>/dev/null ;;
  approve|reject) docker compose --profile core --profile pipeline run --rm --no-deps -T --entrypoint python ocr review.py "$1" "$2" "$reviewer" 2>/dev/null ;;
  correct) f=$(cd "$(dirname "$3")" && pwd)/$(basename "$3")
           docker compose --profile core --profile pipeline run --rm --no-deps -T -v "$f:/in/corrected.txt:ro" --entrypoint python ocr \
             review.py correct "$2" "$reviewer" /in/corrected.txt 2>/dev/null ;;
  *) sed -n '2,12p' "$0"; exit 1 ;;
esac
