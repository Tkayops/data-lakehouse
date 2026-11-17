"""Approve a registered model version for use: the human step after training.

    docker compose --profile core --profile ml --profile ml-jobs run --rm ml-approve \\
        --version 3 --approver "Name, role" --reason "Reviewed model card; meets the agreed thresholds"

Copies that version of readmission_30d (where training registers candidates) into readmission_30d_production,
makes the copy `champion`, and records who approved it, when and why, as version tags on both; the previous
champion is tagged `retired`. Refuses versions that are not pending approval, and versions trained on synthetic
data unless --allow-synthetic is given (for demonstrations only).

Enforced by MLflow's sign-in: only the MLflow user `approver` can change readmission_30d_production
(ml/mlflow/bootstrap_users.py), and the training job signs in as `trainer`, which cannot.
"""

import argparse
import datetime as dt
import sys

from mlflow import MlflowClient

CANDIDATES = "readmission_30d"
PRODUCTION = "readmission_30d_production"


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--version", required=True)
    ap.add_argument("--approver", required=True, help="name and role of the person approving")
    ap.add_argument("--reason", required=True, help="why it is approved; recorded with the version")
    ap.add_argument("--allow-synthetic", action="store_true", help="allow a model trained on synthetic data (demo only)")
    args = ap.parse_args()

    client = MlflowClient()
    mv = client.get_model_version(CANDIDATES, args.version)
    status = mv.tags.get("approval_status")
    if status != "pending":
        sys.exit(f"refused: version {mv.version} has approval_status={status!r}; only pending versions can be approved")
    data = client.get_run(mv.run_id).data.tags.get("data", "")
    if "synthetic" in data and not args.allow_synthetic:
        sys.exit(f"refused: version {mv.version} was trained on {data} data; retrain on real data first "
                 "(or pass --allow-synthetic for a demonstration)")

    try:
        previous = client.get_model_version_by_alias(PRODUCTION, "champion")
    except Exception:
        previous = None
    now = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
    approved = client.copy_model_version(f"models:/{CANDIDATES}/{mv.version}", PRODUCTION)
    record = {"approval_status": "approved", "approved_by": args.approver, "approved_at": now, "approval_reason": args.reason}
    for key, value in {**record, "source_version": f"{CANDIDATES}/{mv.version}", "data": data}.items():
        client.set_model_version_tag(PRODUCTION, approved.version, key, value)
    for key, value in {**record, "promoted_to": f"{PRODUCTION}/{approved.version}"}.items():
        client.set_model_version_tag(CANDIDATES, mv.version, key, value)
    client.set_registered_model_alias(PRODUCTION, "champion", approved.version)
    if previous and previous.version != approved.version:
        client.set_model_version_tag(PRODUCTION, previous.version, "approval_status", "retired")
        client.set_model_version_tag(PRODUCTION, previous.version, "retired_at", now)
    print(f"{CANDIDATES} version {mv.version} approved by {args.approver} at {now}: now {PRODUCTION} version "
          f"{approved.version}, alias champion" + (f"; version {previous.version} retired" if previous else ""))

if __name__ == "__main__":
    main()
