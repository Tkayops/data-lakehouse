"""Drift and accuracy report for the 30-day readmission model (pilot week 3), with Evidently.

    docker compose --profile core --profile ml --profile ml-jobs run --rm ml-drift

Model: the approved `champion` of readmission_30d_production, or, while none is approved, the newest `candidate` of
readmission_30d (the report says which).
Reference: for drift, the stays that model version was trained on (training_stays.csv in its MLflow run, split
`train`); for accuracy, its held-out test stays (split `test`), since accuracy on the training stays is inflated.
Current: discharges in the most recent CURRENT_MONTHS months of ml.readmission_features. Data drift uses all of them;
accuracy uses those whose 30-day outcome is known (label_complete).

Logs a run to the MLflow experiment readmission-30d-monitoring, signed in as `monitor`: the two Evidently reports
(HTML), accuracy by age band, sex and facility (CSV; groups under 5 hidden, AUROC only with 10 readmissions and 10
non-readmissions), summary metrics, and the tag `alert` when drift or accuracy crosses a limit. Reads the warehouse
as hdw_ml (de-identified ML zone only).
"""
import datetime as dt
import json
import os
import sys
import tempfile

import mlflow
import numpy as np
import pandas as pd
from mlflow import MlflowClient
from sklearn.metrics import roc_auc_score

sys.path.insert(0, os.environ.get("HDW_ML_LIB", "/srv/ml/lib"))
from hdw_ml import read_sql  # noqa: E402

PRODUCTION, CANDIDATES, EXPERIMENT = "readmission_30d_production", "readmission_30d", "readmission-30d-monitoring"
CURRENT_MONTHS = int(os.environ.get("DRIFT_CURRENT_MONTHS", "6"))
DRIFT_SHARE_LIMIT = 0.30     # alert when 30% or more of the features drift
AUROC_DROP_LIMIT = 0.10      # alert when current AUROC is 0.10 or more below the model's test AUROC
MIN_CELL, MIN_EVENTS = 5, 10
NUMERIC = ["age_years", "length_of_stay_days", "n_diagnoses", "last_systolic_bp", "last_heart_rate", "last_spo2",
           "last_temperature_c", "prior_admissions_365d", "days_since_last_discharge", "prior_visits_180d",
           "prior_no_shows_365d"]
CATEGORICAL = ["sex", "admission_type", "discharge_disposition", "facility_id"]
SUBGROUPS = {"age_band": "Age band", "sex": "Sex", "facility_id": "Facility"}


def resolve_model(client: MlflowClient):
    try:
        return client.get_model_version_by_alias(PRODUCTION, "champion"), True
    except Exception:
        return client.get_model_version_by_alias(CANDIDATES, "candidate"), False


def load_features() -> pd.DataFrame:
    df = read_sql("select * from ml.readmission_features")
    df["discharge_month"] = pd.to_datetime(df["discharge_month"])
    for c in NUMERIC:
        df[c] = pd.to_numeric(df[c]).astype(float)
    for c in [c for c in df.columns if c.startswith("dx_")]:
        df[c] = df[c].astype(bool)
    for c in CATEGORICAL + ["age_band"]:
        df[c] = df[c].astype(object)
    df["readmitted_30d"] = df["readmitted_30d"].astype(int)
    return df


def group_accuracy(frame: pd.DataFrame, window: str, threshold: float) -> list[dict]:
    rows = []
    for col, label in SUBGROUPS.items():
        for value, g in frame.groupby(col, dropna=False):
            n, events = len(g), int(g["readmitted_30d"].sum())
            row = {"window": window, "group": label, "value": str(value), "stays": n if n >= MIN_CELL else "<5"}
            if n >= MIN_CELL:
                flagged = g["score"] >= threshold
                row.update({
                    "readmission_rate": round(events / n, 3) if events >= MIN_CELL else "suppressed",
                    "mean_predicted": round(g["score"].mean(), 3),
                    "flagged_share": round(flagged.mean(), 3),
                    "auroc": round(roc_auc_score(g["readmitted_30d"], g["score"]), 3)
                    if min(events, n - events) >= MIN_EVENTS else "too few events",
                    "sensitivity": round(flagged[g["readmitted_30d"] == 1].mean(), 3) if events >= MIN_EVENTS else "too few events",
                })
            rows.append(row)
    return rows


def drifted_share(snapshot) -> tuple[float, int]:
    """Share and count of drifted columns from Evidently's DriftedColumnsCount metric."""
    for m in snapshot.dict().get("metrics", []):
        name = str(m.get("metric_name") or m.get("metric_id") or "")
        if "DriftedColumnsCount" in name:
            v = m["value"]
            return float(v["share"]), int(v["count"])
    raise RuntimeError("Evidently report has no DriftedColumnsCount metric")


def main():
    os.environ.setdefault("MLFLOW_TRACKING_URI", "http://mlflow:5000")
    client = MlflowClient()
    mv, approved = resolve_model(client)
    run = client.get_run(mv.run_id)
    features = run.data.params["features"].split(",")
    threshold = float(run.data.metrics["flag_threshold"])
    model = mlflow.sklearn.load_model(f"models:/{mv.name}/{mv.version}")

    df = load_features()
    df["score"] = model.predict_proba(df[features])[:, 1]
    with tempfile.TemporaryDirectory() as tmp:
        stays = pd.read_csv(mlflow.artifacts.download_artifacts(run_id=mv.run_id, artifact_path="training_stays.csv", dst_path=tmp))
    reference = df[df["stay_key"].isin(stays.loc[stays["split"] == "train", "stay_key"])]
    held_out = df[df["stay_key"].isin(stays.loc[stays["split"] == "test", "stay_key"])]
    newest = df["discharge_month"].max()
    current = df[df["discharge_month"] > newest - pd.DateOffset(months=CURRENT_MONTHS)]
    labelled = current[current["label_complete"]]
    if reference.empty or current.empty:
        sys.exit(f"nothing to compare: {len(reference)} reference and {len(current)} current stays")

    from evidently import BinaryClassification, DataDefinition, Dataset, Report
    from evidently.presets import ClassificationPreset, DataDriftPreset

    binary = [f for f in features if f.startswith("dx_")]
    definition = DataDefinition(
        numerical_columns=[f for f in features if f in NUMERIC] + ["score"],
        categorical_columns=[f for f in features if f in CATEGORICAL] + binary,
        classification=[BinaryClassification(target="readmitted_30d", prediction_probas="score")])
    cols = features + ["score", "readmitted_30d"]

    def dataset(frame):
        out = frame[cols].copy()
        out[binary] = out[binary].astype(str)
        return Dataset.from_pandas(out, data_definition=definition)

    drift = Report([DataDriftPreset(columns=features + ["score"])]).run(dataset(current), dataset(reference))
    share, count = drifted_share(drift)
    accuracy = Report([ClassificationPreset()]).run(dataset(labelled), dataset(held_out)) if len(labelled) else None

    current_auroc = roc_auc_score(labelled["readmitted_30d"], labelled["score"]) if labelled["readmitted_30d"].nunique() == 2 else float("nan")
    reference_auroc = float(run.data.metrics.get("test_auroc", float("nan")))
    alerts = []
    if share >= DRIFT_SHARE_LIMIT:
        alerts.append(f"{count} of {len(features) + 1} columns drifted ({share:.0%})")
    if not np.isnan(current_auroc) and current_auroc <= reference_auroc - AUROC_DROP_LIMIT:
        alerts.append(f"AUROC {current_auroc:.3f} against {reference_auroc:.3f} at training")

    window = f"{(newest - pd.DateOffset(months=CURRENT_MONTHS - 1)):%Y-%m} to {newest:%Y-%m}"
    groups = pd.DataFrame(group_accuracy(held_out, "reference (model's test stays)", threshold)
                          + group_accuracy(labelled, "current", threshold))
    mlflow.set_experiment(EXPERIMENT)
    with mlflow.start_run(run_name=f"drift-{dt.date.today():%Y-%m-%d}") as r:
        mlflow.set_tags({"model": mv.name, "model_version": mv.version, "model_approved": str(approved).lower(),
                         "alert": "true" if alerts else "false", "data": run.data.tags.get("data", "")})
        mlflow.log_params({"current_window": window, "current_months": CURRENT_MONTHS,
                           "reference": "training stays (drift); test stays (accuracy)",
                           "drift_share_limit": DRIFT_SHARE_LIMIT, "auroc_drop_limit": AUROC_DROP_LIMIT})
        metrics = {"reference_stays": len(reference), "reference_test_stays": len(held_out), "current_stays": len(current), "current_labelled_stays": len(labelled),
                   "drifted_columns": count, "drifted_share": share, "current_auroc": current_auroc,
                   "reference_test_auroc": reference_auroc, "current_flagged_share": float((current["score"] >= threshold).mean()),
                   "current_mean_score": float(current["score"].mean()), "reference_mean_score": float(reference["score"].mean())}
        mlflow.log_metrics({k: float(v) for k, v in metrics.items() if not (isinstance(v, float) and np.isnan(v))})
        with tempfile.TemporaryDirectory() as tmp:
            drift.save_html(f"{tmp}/data_drift.html")
            mlflow.log_artifact(f"{tmp}/data_drift.html")
            if accuracy is not None:
                accuracy.save_html(f"{tmp}/accuracy.html")
                mlflow.log_artifact(f"{tmp}/accuracy.html")
        mlflow.log_text(groups.to_csv(index=False), "accuracy_by_group.csv")
        mlflow.log_text(json.dumps({"alerts": alerts, **{k: (None if isinstance(v, float) and np.isnan(v) else v)
                                                         for k, v in metrics.items()}}, indent=2, default=str), "summary.json")
    status = "not approved" if not approved else "approved"
    print(f"drift: {mv.name} version {mv.version} ({status}); current {window}: {len(current)} stays, "
          f"{len(labelled)} with known outcome; {count} drifted columns ({share:.0%}); AUROC "
          f"{current_auroc:.3f} (training test {reference_auroc:.3f}); "
          + (f"ALERT: {'; '.join(alerts)}" if alerts else "no alert") + f"; MLflow run {r.info.run_id}")
    if alerts and os.environ.get("DRIFT_FAIL_ON_ALERT") == "1":
        sys.exit(3)  # the scheduled run fails, so the alert shows in Airflow


if __name__ == "__main__":
    main()
