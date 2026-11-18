"""Backup sidecar. Creates the object-storage buckets, then takes a full base backup at start and every
BACKUP_INTERVAL_HOURS, deletes backups outside the retention window (governance.retention_policy, item
'warehouse backups'; BACKUP_RETENTION when the table cannot be read), and records each run in audit.pipeline_run
(Prometheus alerts when the last good backup is too old). WAL is archived continuously by the warehouse itself.
"""
import datetime as dt
import json
import os
import subprocess
import sys
import time
import uuid

import boto3
from botocore.exceptions import ClientError

ENDPOINT = os.environ["HDW_S3_ENDPOINT"]
DEST = os.environ.get("HDW_BACKUP_DEST", "s3://hdw-backups/warehouse")
SERVER = os.environ.get("HDW_BACKUP_SERVER", "warehouse")
INTERVAL_H = float(os.environ.get("BACKUP_INTERVAL_HOURS", "24"))
RETENTION = os.environ.get("BACKUP_RETENTION", "RECOVERY WINDOW OF 7 DAYS")
BUCKETS = ["hdw-backups", "hdw-lakehouse", "hdw-mlflow", "hdw-documents"]


def ensure_buckets():
    s3 = boto3.client("s3", endpoint_url=ENDPOINT)
    for b in BUCKETS:
        try:
            s3.head_bucket(Bucket=b)
        except ClientError:
            s3.create_bucket(Bucket=b)
            print(f"backup: created bucket {b}", flush=True)


def record(run_id, started, status, details):
    sql = ("INSERT INTO audit.pipeline_run (run_id, pipeline, started_at, finished_at, status, details) "
           "VALUES (:'id', 'backup', :'start', now(), :'status', :'details'::jsonb)")
    subprocess.run(["psql", "-v", "ON_ERROR_STOP=1", "-q", "-h", "warehouse", "-U", "postgres", "-d", "hdw",
                    "-v", f"id={run_id}", "-v", f"start={started}", "-v", f"status={status}",
                    "-v", f"details={json.dumps(details)}"], input=sql, text=True, check=False)


def retention_policy() -> str:
    """The recovery window from governance.retention_policy, in whole days (at least 1)."""
    r = subprocess.run(["psql", "-h", "warehouse", "-U", "postgres", "-d", "hdw", "-tAc",
                        "SELECT greatest(1, ceil(extract(epoch FROM keep) / 86400))::int FROM governance.retention_policy "
                        "WHERE item = 'warehouse backups'"], capture_output=True, text=True)
    days = r.stdout.strip()
    return f"RECOVERY WINDOW OF {days} DAYS" if r.returncode == 0 and days.isdigit() else RETENTION


def backup_once():
    run_id, started = f"backup:{uuid.uuid4()}", dt.datetime.now(dt.timezone.utc).isoformat()
    cmd = ["barman-cloud-backup", "--endpoint-url", ENDPOINT, "--gzip", "--immediate-checkpoint",
           "-h", "warehouse", "-p", "5432", "-U", "postgres", "-d", "hdw", DEST, SERVER]
    t0 = time.monotonic()
    r = subprocess.run(cmd, capture_output=True, text=True)
    details = {"seconds": round(time.monotonic() - t0, 1), "returncode": r.returncode, "stderr": r.stderr[-800:]}
    if r.returncode == 0:
        policy = retention_policy()
        d = subprocess.run(["barman-cloud-backup-delete", "--endpoint-url", ENDPOINT, "--retention-policy", policy, DEST, SERVER],
                           capture_output=True, text=True)
        details.update(retention=policy, retention_returncode=d.returncode)
    record(run_id, started, "success" if r.returncode == 0 else "failed", details)
    print(f"backup: {'success' if r.returncode == 0 else 'FAILED'} in {details['seconds']}s", flush=True)
    return r.returncode == 0


if __name__ == "__main__":
    for attempt in range(30):
        try:
            ensure_buckets()
            break
        except Exception as e:  # object store still starting
            print(f"backup: waiting for object storage ({e.__class__.__name__})", flush=True)
            time.sleep(5)
    if "--once" in sys.argv:
        sys.exit(0 if backup_once() else 1)
    while True:
        backup_once()
        time.sleep(INTERVAL_H * 3600)
