"""Review of scanned pages Tesseract was unsure of (scripts/review-scan.sh) and loading scans into the inbox
(scripts/ingest-scans.sh). Runs in the OCR worker's image, with its logins.

    python review.py list                         documents waiting for review (no text shown)
    python review.py show ID                      the OCR text, for the reviewer to compare with the original
    python review.py fetch ID DIR                 the original file, to look at
    python review.py approve ID REVIEWER          the text is right
    python review.py correct ID REVIEWER FILE     replace the text with FILE's (the corrected transcription)
    python review.py reject ID REVIEWER           unreadable or wrong patient: the text is withheld everywhere
    python review.py ingest DIR                   put DIR's files (each with <file>.json beside it) in the inbox
"""
import os
import sys

import psycopg

from ocr import BUCKET, REVIEW_BELOW, s3

WAITING = """SELECT d.document_id, d.patient_no, d.document_type, d.page_count, d.ocr_confidence, d.received_at
               FROM staging.scanned_documents d LEFT JOIN staging.scanned_document_reviews r USING (document_id)
              WHERE r.document_id IS NULL AND d.ocr_confidence < %s ORDER BY d.received_at"""


def db():
    return psycopg.connect(os.environ["OCR_DSN"], application_name="hdw-ocr-review")


def decide(doc_id, decision, reviewer, text=None):
    with db() as conn:
        found = conn.execute("SELECT 1 FROM staging.scanned_documents WHERE document_id = %s", (doc_id,)).fetchone()
        if not found:
            sys.exit(f"no scanned document {doc_id}")
        conn.execute("""INSERT INTO staging.scanned_document_reviews (document_id, decision, corrected_text, reviewer)
                        VALUES (%s, %s, %s, %s)
                        ON CONFLICT (document_id) DO UPDATE SET decision = EXCLUDED.decision,
                            corrected_text = EXCLUDED.corrected_text, reviewer = EXCLUDED.reviewer, reviewed_at = now()""",
                     (doc_id, decision, text, reviewer))
    print(f"{doc_id}: {decision} by {reviewer}; published with the next pipeline run")


def main(a):
    if a[:1] == ["list"]:
        with db() as conn:
            rows = conn.execute(WAITING, (REVIEW_BELOW,)).fetchall()
        for r in rows:
            print(f"{r[0]}  patient {r[1]}  {r[2]}  {r[3]} page(s)  confidence {r[4]}  received {r[5]:%Y-%m-%d %H:%M}")
        print(f"{len(rows)} document(s) waiting for review")
    elif a[:1] == ["show"] and len(a) == 2:
        with db() as conn:
            r = conn.execute("SELECT ocr_text FROM staging.scanned_documents WHERE document_id = %s", (a[1],)).fetchone()
        print(r[0] if r else f"no scanned document {a[1]}")
    elif a[:1] == ["fetch"] and len(a) == 3:
        with db() as conn:
            r = conn.execute("SELECT storage_uri, original_name FROM staging.scanned_documents WHERE document_id = %s",
                             (a[1],)).fetchone()
        if not r:
            sys.exit(f"no scanned document {a[1]}")
        key = r[0].split(f"s3://{BUCKET}/", 1)[1]
        dest = os.path.join(a[2], f"{a[1]}{os.path.splitext(r[1])[1]}")
        s3().download_file(BUCKET, key, dest)
        print(f"saved {dest}")
    elif a[:1] == ["approve"] and len(a) == 3:
        decide(a[1], "approved", a[2])
    elif a[:1] == ["correct"] and len(a) == 4:
        decide(a[1], "corrected", a[2], open(a[3]).read())
    elif a[:1] == ["reject"] and len(a) == 3:
        decide(a[1], "rejected", a[2])
    elif a[:1] == ["ingest"] and len(a) == 2:
        c, n = s3(), 0
        for name in sorted(os.listdir(a[1])):
            path = os.path.join(a[1], name)
            if name.endswith(".json") or not os.path.isfile(path):
                continue
            if not os.path.exists(path + ".json"):
                print(f"skipped {name}: no {name}.json beside it")
                continue
            c.upload_file(path + ".json", BUCKET, f"inbox/{name}.json")   # metadata first: the worker waits for both
            c.upload_file(path, BUCKET, f"inbox/{name}")
            n += 1
        print(f"put {n} file(s) in the inbox; the OCR worker reads it every 30 seconds")
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
