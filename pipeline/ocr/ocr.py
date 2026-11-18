"""OCR worker for scanned paper (migration 026).

Every POLL_S seconds it takes each file in s3://hdw-documents/inbox/ that has its metadata file beside it
(<file>.json: {"patient_no": ..., "facility_id": ..., "document_type": ..., optional "confidentiality",
"sensitivity": [...], "received_at"}), and:
  1. keeps the original unchanged at s3://hdw-documents/originals/<sha256><ext> (the same file twice is one document);
  2. reads its text with Tesseract: images directly (multi-page TIFF too), PDFs page by page as 300 dpi images,
     unless a PDF already carries text; the confidence is the mean of Tesseract's word confidences;
  3. lands one row in staging.scanned_documents (dbt publishes it to diagnostics.scanned_document; below
     REVIEW_BELOW confidence it waits for a person, scripts/review-scan.sh);
  4. removes the file and its metadata from the inbox. A file that fails goes to inbox-failed/ with an .error note.
No text or patient detail is logged: only file names, page counts and confidence.

    python ocr.py            (the service)
    python ocr.py --once     process the inbox once and exit
"""
import csv
import datetime as dt
import hashlib
import io
import json
import mimetypes
import os
import subprocess
import sys
import tempfile
import time

import boto3
import psycopg
from botocore.exceptions import ClientError

BUCKET = "hdw-documents"
POLL_S = int(os.environ.get("OCR_POLL_SECONDS", "30"))
REVIEW_BELOW = float(os.environ.get("OCR_REVIEW_BELOW", "80"))
DOC_TYPES = {"lab_report", "imaging_report", "referral_letter", "discharge_letter", "consent_form", "other"}
KINDS = {".pdf": "application/pdf", ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
         ".tif": "image/tiff", ".tiff": "image/tiff"}


def s3():
    return boto3.client("s3", endpoint_url=os.environ["HDW_S3_ENDPOINT"])


def ensure_bucket(c):
    try:
        c.head_bucket(Bucket=BUCKET)
    except ClientError:
        c.create_bucket(Bucket=BUCKET)


def tesseract(image_path: str) -> tuple[str, list[float], int]:
    """Text, word confidences and page count of one image (all pages of a multi-page TIFF)."""
    out = subprocess.run(["tesseract", image_path, "stdout", "-l", "eng", "--psm", "3", "tsv"],
                         capture_output=True, text=True, check=True, timeout=300).stdout
    lines, confs, current, pages = [], [], None, set()
    for row in csv.DictReader(io.StringIO(out), delimiter="\t", quoting=csv.QUOTE_NONE):
        pages.add(row.get("page_num"))
        word = (row.get("text") or "").strip()
        if row.get("level") != "5" or not word:
            continue
        key = (row["page_num"], row["block_num"], row["par_num"], row["line_num"])
        if key != current:
            lines.append([])
            current = key
        lines[-1].append(word)
        confs.append(float(row["conf"]))
    return "\n".join(" ".join(words) for words in lines), confs, max(len(pages), 1)


def read_text(path: str, kind: str) -> tuple[str, float | None, int, str]:
    """(text, mean confidence or None when no OCR was needed, pages, engine)."""
    if kind == "application/pdf":
        info = subprocess.run(["pdfinfo", path], capture_output=True, text=True, check=True).stdout
        pages = int(next((l.split(":", 1)[1] for l in info.splitlines() if l.startswith("Pages:")), "1"))
        embedded = subprocess.run(["pdftotext", "-layout", path, "-"], capture_output=True, text=True, check=True).stdout
        if len(embedded.strip()) > 40 * pages:   # a born-digital PDF: its own text, no OCR
            return embedded.strip(), None, pages, "pdftotext"
        texts, confs = [], []
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(["pdftoppm", "-r", "300", "-gray", "-png", path, os.path.join(tmp, "p")], check=True, timeout=600)
            for name in sorted(os.listdir(tmp)):
                t, c, _ = tesseract(os.path.join(tmp, name))
                texts.append(t)
                confs += c
        return "\n\f\n".join(texts), (sum(confs) / len(confs) if confs else 0.0), pages, "tesseract"
    text, confs, pages = tesseract(path)
    return text, (sum(confs) / len(confs) if confs else 0.0), pages, "tesseract"


def metadata(raw: bytes) -> dict:
    m = json.loads(raw)
    missing = [k for k in ("patient_no", "facility_id", "document_type") if not m.get(k)]
    if missing:
        raise ValueError(f"metadata lacks {', '.join(missing)}")
    if m["document_type"] not in DOC_TYPES:
        raise ValueError(f"document_type must be one of {', '.join(sorted(DOC_TYPES))}")
    if m.get("confidentiality", "N") not in ("N", "R", "V"):
        raise ValueError("confidentiality must be N, R or V")
    return m


def process(c, db, key: str):
    name = key.split("/", 1)[1]
    ext = os.path.splitext(name)[1].lower()
    kind = KINDS.get(ext) or mimetypes.guess_type(name)[0]
    if kind not in KINDS.values():
        raise ValueError(f"unsupported file type {ext or '(none)'}: PDF, PNG, JPEG or TIFF")
    meta = metadata(c.get_object(Bucket=BUCKET, Key=key + ".json")["Body"].read())
    body = c.get_object(Bucket=BUCKET, Key=key)["Body"].read()
    sha = hashlib.sha256(body).hexdigest()
    original = f"originals/{sha}{ext}"
    c.put_object(Bucket=BUCKET, Key=original, Body=body, ContentType=kind, Metadata={"sha256": sha})
    with tempfile.NamedTemporaryFile(suffix=ext) as f:
        f.write(body)
        f.flush()
        text, conf, pages, engine = read_text(f.name, kind)
    received = meta.get("received_at") or dt.datetime.now(dt.timezone.utc).isoformat()
    with db.cursor() as cur:
        cur.execute(
            """INSERT INTO staging.scanned_documents (document_id, sha256, patient_no, facility_id, document_type,
                   confidentiality, sensitivity, received_at, original_name, content_type, size_bytes, page_count,
                   storage_uri, ocr_text, ocr_confidence, ocr_engine, processed_at)
               VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, now())
               ON CONFLICT (document_id) DO UPDATE SET ocr_text = EXCLUDED.ocr_text, ocr_confidence = EXCLUDED.ocr_confidence,
                   ocr_engine = EXCLUDED.ocr_engine, page_count = EXCLUDED.page_count, processed_at = now()""",
            ("SCAN-" + sha[:16], sha, meta["patient_no"], meta["facility_id"], meta["document_type"],
             meta.get("confidentiality", "N"), ",".join(meta.get("sensitivity") or []) or None, received, name, kind,
             len(body), pages, f"s3://{BUCKET}/{original}", text, None if conf is None else round(conf, 2), engine))
    db.commit()
    c.delete_object(Bucket=BUCKET, Key=key + ".json")
    c.delete_object(Bucket=BUCKET, Key=key)
    review = conf is not None and conf < REVIEW_BELOW
    print(f"ocr: {name}: {pages} page(s), {engine}"
          + (f", confidence {conf:.1f}" if conf is not None else "") + (" -> needs review" if review else ""), flush=True)


def run_once(c, db) -> int:
    keys = []
    for page in c.get_paginator("list_objects_v2").paginate(Bucket=BUCKET, Prefix="inbox/"):
        keys += [o["Key"] for o in page.get("Contents", [])]
    files = [k for k in keys if not k.endswith(".json") and k + ".json" in keys]
    for key in files:
        try:
            process(c, db, key)
        except Exception as e:  # moved aside with a note; the next file goes on
            db.rollback()
            name = key.split("/", 1)[1]
            for k in (key, key + ".json"):
                c.copy_object(Bucket=BUCKET, Key="inbox-failed/" + k.split("/", 1)[1], CopySource={"Bucket": BUCKET, "Key": k})
                c.delete_object(Bucket=BUCKET, Key=k)
            c.put_object(Bucket=BUCKET, Key=f"inbox-failed/{name}.error", Body=f"{type(e).__name__}: {e}".encode()[:2000])
            print(f"ocr: {name}: FAILED ({type(e).__name__}), moved to inbox-failed/", flush=True)
    return len(files)


def main():
    c = s3()
    for attempt in range(30):
        try:
            ensure_bucket(c)
            break
        except Exception:
            time.sleep(5)
    with psycopg.connect(os.environ["OCR_DSN"], application_name="hdw-ocr") as db:
        if "--once" in sys.argv:
            print(f"ocr: processed {run_once(c, db)} file(s)", flush=True)
            return
        print("ocr: started", flush=True)
        while True:
            run_once(c, db)
            time.sleep(POLL_S)


if __name__ == "__main__":
    main()
