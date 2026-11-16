"""Approve a registered model version for use: the human step after training.

    docker compose --profile core --profile ml --profile ml-jobs run --rm ml-train python3 /srv/ml/readmission/approve.py \\
        --version 3 --approver "Name, role" --reason "Reviewed model card; meets the agreed thresholds"

Moves the alias `champion` to that version and records who approved it, when and why, as version tags; the
previous champion is tagged `retired`. Refuses versions that are not pending approval, and versions trained on
synthetic data unless --allow-synthetic is given (for demonstrations only).

MLflow runs without sign-in in the pilot, so this script is the agreed procedure, not an enforced control.
Production: MLflow behind Keycloak, with only the model-approver role allowed to set aliases.
"""

import argparse
import datetime as dt
import sys

from mlflow import MlflowClient

MODEL_NAME = "readmission_30d"


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--version", required=True)
    ap.add_argument("--approver", required=True, help="name and role of the person approving")
    ap.add_argument("--reason", required=True, help="why it is approved; recorded with the version")
    ap.add_argument("--allow-synthetic", action="store_true", help="allow a model trained on synthetic data (demo only)")
    args = ap.parse_args()

    client = MlflowClient()
    mv = client.get_model_version(MODEL_NAME, args.version)
    status = mv.tags.get("approval_status")
    if status != "pending":
        sys.exit(f"refused: version {mv.version} has approval_status={status!r}; only pending versions can be approved")
    data = client.get_run(mv.run_id).data.tags.get("data", "")
    if "synthetic" in data and not args.allow_synthetic:
        sys.exit(f"refused: version {mv.version} was trained on {data} data; retrain on real data first "
                 "(or pass --allow-synthetic for a demonstration)")

    try:
        previous = client.get_model_version_by_alias(MODEL_NAME, "champion")
    except Exception:
        previous = None
    now = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
    for key, value in {"approval_status": "approved", "approved_by": args.approver, "approved_at": now,
                       "approval_reason": args.reason}.items():
        client.set_model_version_tag(MODEL_NAME, mv.version, key, value)
    client.set_registered_model_alias(MODEL_NAME, "champion", mv.version)
    if previous and previous.version != mv.version:
        client.set_model_version_tag(MODEL_NAME, previous.version, "approval_status", "retired")
        client.set_model_version_tag(MODEL_NAME, previous.version, "retired_at", now)
    print(f"{MODEL_NAME} version {mv.version} is now champion (approved by {args.approver} at {now})"
          + (f"; version {previous.version} retired" if previous and previous.version != mv.version else ""))


if __name__ == "__main__":
    main()
