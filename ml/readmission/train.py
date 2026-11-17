"""Train, evaluate and register the 30-day readmission model.

    docker compose --profile core --profile ml --profile ml-jobs run --rm ml-train

Reads ml.readmission_features as hdw_ml (de-identified, consent-filtered, point in time). Splits by time:
train on the oldest discharges, choose between a logistic regression and a gradient-boosting challenger on a
validation window, then refit and report once on the most recent, untouched test window: discrimination with
bootstrap confidence intervals, calibration, the follow-up flag rule, and the same by age band, sex and facility.

Logs everything to MLflow (experiment readmission-30d), including the model card, and registers the model as
readmission_30d with the alias `candidate`. Approval is a human step (ml/readmission/approve.py, run as the MLflow
user `approver`): it copies the version into readmission_30d_production and makes it `champion`. This job signs in
as `trainer`, which cannot change readmission_30d_production.
"""

import datetime as dt
import hashlib
import os
import sys

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import mlflow  # noqa: E402
import numpy as np  # noqa: E402
import pandas as pd  # noqa: E402
import sklearn  # noqa: E402
from mlflow import MlflowClient  # noqa: E402
from mlflow.models import infer_signature  # noqa: E402
from sklearn.compose import ColumnTransformer  # noqa: E402
from sklearn.ensemble import HistGradientBoostingClassifier  # noqa: E402
from sklearn.impute import SimpleImputer  # noqa: E402
from sklearn.linear_model import LogisticRegression  # noqa: E402
from sklearn.metrics import average_precision_score, brier_score_loss, roc_auc_score  # noqa: E402
from sklearn.pipeline import Pipeline  # noqa: E402
from sklearn.preprocessing import OneHotEncoder, StandardScaler  # noqa: E402

from hdw_ml import read_sql  # noqa: E402

MODEL_NAME = "readmission_30d"
EXPERIMENT = "readmission-30d"
TEST_MONTHS = 6          # most recent complete months: the untouched test window
VALID_MONTHS = 6         # the months before that: used only to choose the model
FLAG_SHARE = 0.20        # the follow-up rule flags the riskiest 20% of discharges
MIN_CELL = 5             # counts under 5 are shown as "<5", as everywhere else in the warehouse
MIN_EVENTS = 10          # a group needs 10 readmissions and 10 non-readmissions for AUROC or sensitivity
BOOTSTRAP = 1000
SEED = 20261107

NUMERIC = ["age_years", "length_of_stay_days", "n_diagnoses", "last_systolic_bp", "last_heart_rate", "last_spo2",
           "last_temperature_c", "prior_admissions_365d", "days_since_last_discharge", "prior_visits_180d",
           "prior_no_shows_365d"]
BINARY = ["dx_diabetes", "dx_heart_failure", "dx_hypertension", "dx_chronic_lung", "dx_pneumonia", "dx_tuberculosis",
          "dx_malaria", "dx_hip_fracture"]
CATEGORICAL = ["sex", "admission_type", "discharge_disposition", "facility_id"]
FEATURES = NUMERIC + BINARY + CATEGORICAL
SUBGROUPS = {"age_band": "Age band", "sex": "Sex", "facility_id": "Facility"}
# MLflow saves models with skops, which refuses types it cannot load safely unless they are listed. These were
# reviewed: this job writes the file itself, and only the MLflow server holds the key to its storage bucket.
SKOPS_TRUSTED = {
    "logistic_regression": ["numpy.dtype"],
    "gradient_boosting": ["numpy.dtype", "sklearn.ensemble._hist_gradient_boosting.predictor.TreePredictor"],
}


def preprocessor() -> ColumnTransformer:
    return ColumnTransformer([
        ("num", Pipeline([("impute", SimpleImputer(strategy="median", add_indicator=True)),
                          ("scale", StandardScaler())]), NUMERIC),
        ("bin", "passthrough", BINARY),
        ("cat", OneHotEncoder(handle_unknown="ignore", min_frequency=10, sparse_output=False), CATEGORICAL),
    ])


CANDIDATES = {
    "logistic_regression": lambda: Pipeline([("pre", preprocessor()),
                                             ("clf", LogisticRegression(C=0.5, max_iter=2000))]),
    "gradient_boosting": lambda: Pipeline([("pre", preprocessor()),
                                           ("clf", HistGradientBoostingClassifier(
                                               max_depth=3, learning_rate=0.05, max_iter=200,
                                               l2_regularization=1.0, random_state=SEED))]),
}


def load() -> pd.DataFrame:
    df = read_sql("select * from ml.readmission_features where label_complete order by discharge_month, stay_key")
    df["discharge_month"] = pd.to_datetime(df["discharge_month"])
    for c in NUMERIC:
        df[c] = pd.to_numeric(df[c]).astype(float)
    for c in BINARY:
        df[c] = df[c].astype(bool)
    for c in CATEGORICAL + ["age_band"]:
        df[c] = df[c].astype(object)
    df["readmitted_30d"] = df["readmitted_30d"].astype(int)
    return df


def split(df):
    months = sorted(df["discharge_month"].unique())
    if len(months) < TEST_MONTHS + VALID_MONTHS + 6:
        sys.exit(f"only {len(months)} months of complete labels; need at least {TEST_MONTHS + VALID_MONTHS + 6}")
    test_start, valid_start = months[-TEST_MONTHS], months[-(TEST_MONTHS + VALID_MONTHS)]
    train = df[df["discharge_month"] < valid_start]
    valid = df[(df["discharge_month"] >= valid_start) & (df["discharge_month"] < test_start)]
    test = df[df["discharge_month"] >= test_start]
    return train, valid, test


def auroc(y, p):
    return roc_auc_score(y, p) if 0 < y.sum() < len(y) else float("nan")


def bootstrap_ci(y, p, rng):
    y, p, n, stats = np.asarray(y), np.asarray(p), len(y), []
    for _ in range(BOOTSTRAP):
        i = rng.integers(0, n, n)
        if 0 < y[i].sum() < n:
            stats.append(roc_auc_score(y[i], p[i]))
    return np.percentile(stats, [2.5, 97.5])


def calibration(y, p):
    """Calibration slope and intercept: refit the outcome on the model's log-odds (1 and 0 are perfect)."""
    logit = np.log(np.clip(p, 1e-6, 1 - 1e-6) / (1 - np.clip(p, 1e-6, 1 - 1e-6))).reshape(-1, 1)
    m = LogisticRegression(C=1e6, max_iter=1000).fit(logit, y)
    return float(m.coef_[0][0]), float(m.intercept_[0])


def count(n):
    return f"<{MIN_CELL}" if n < MIN_CELL else str(n)


def pct(x):
    return "n/a" if x is None or (isinstance(x, float) and np.isnan(x)) else f"{100 * x:.1f}%"


def subgroup_table(test, p, threshold):
    rows = []
    for col, label in SUBGROUPS.items():
        for value, g in test.assign(p=p).groupby(col, sort=True):
            y, pos = g["readmitted_30d"].to_numpy(), int(g["readmitted_30d"].sum())
            enough = pos >= MIN_EVENTS and len(g) - pos >= MIN_EVENTS
            flagged = g["p"] >= threshold
            rows.append({
                "group": label, "value": value, "stays": count(len(g)), "readmitted": count(pos),
                "observed_rate": pct(pos / len(g)) if len(g) >= MIN_CELL and pos >= MIN_CELL else "suppressed",
                "mean_predicted": pct(g["p"].mean()) if len(g) >= MIN_CELL else "suppressed",
                "flagged": pct(flagged.mean()) if len(g) >= MIN_CELL else "suppressed",
                "auroc": f"{auroc(y, g['p']):.2f}" if enough else "too few to measure",
                "sensitivity": pct(flagged[g["readmitted_30d"] == 1].mean()) if enough else "too few to measure",
            })
    return pd.DataFrame(rows)


def calibration_plot(y, p):
    fig, ax = plt.subplots(figsize=(5, 5))
    bins = pd.qcut(pd.Series(p), q=5, duplicates="drop")
    frame = pd.DataFrame({"y": y, "p": p, "bin": bins.to_numpy()}).groupby("bin", observed=True).agg(p=("p", "mean"), y=("y", "mean"))
    hi = max(frame.max().max(), 0.05) * 1.15
    ax.plot([0, hi], [0, hi], color="#9AABA6", lw=1, label="perfect calibration")
    ax.plot(frame["p"], frame["y"], marker="o", color="#0C6670", lw=2, label="model (risk quintiles)")
    ax.set(xlim=(0, hi), ylim=(0, hi), xlabel="Predicted readmission risk", ylabel="Observed readmission rate",
           title="Calibration on the test window")
    ax.legend(frameon=False, loc="upper left")
    fig.tight_layout()
    return fig


def model_card(ctx) -> str:
    m, flow = ctx["metrics"], ctx["flow"]
    flow_rows = "\n".join(f"| {r.step} | {r.description} | {int(r.stays) if pd.notna(r.stays) else f'<{MIN_CELL}'} |"
                          for r in flow.itertuples())
    sub = ctx["subgroups"]
    sub_rows = "\n".join("| " + " | ".join(str(v) for v in r) + " |" for r in sub.itertuples(index=False))
    cands = "\n".join(f"| {k} | {v:.3f} |" for k, v in ctx["valid_scores"].items())
    return f"""# Model card: 30-day readmission risk, version {ctx['version']}

**Status: candidate, not approved for use.** Trained {ctx['trained_on']} on the **synthetic demo data**. These
results show the pipeline works; they say nothing about how the model would perform on real patients.

## Intended use
Estimate, at discharge, the chance that an inpatient is readmitted to hospital within 30 days, so that discharge
teams can prioritise follow-up calls and discharge planning for the riskiest {int(FLAG_SHARE * 100)}% of discharges.
It is decision support for care teams: it never replaces clinical judgement.

**Not for:** decisions about coverage, payment or eligibility; patients the model never saw in training (patients
who refused research use, and stays with a confidentiality or sensitivity label); deaths and transfers.

## Data
Source: `ml.readmission_features` (de-identified: research IDs and stay keys, ages top-coded at 90, discharge month
only, sensitive diagnosis codes removed). Features use only what was recorded by the moment of discharge.
Label: another admission within 30 days of discharge (not counting restricted stays).

| Step | Cohort | Stays |
|---|---|---|
{flow_rows}

| Window | Discharges | Stays | Readmitted |
|---|---|---|---|
| Training | {ctx['periods']['train']} | {len(ctx['train'])} | {count(int(ctx['train'].readmitted_30d.sum()))} |
| Validation (model choice only) | {ctx['periods']['valid']} | {len(ctx['valid'])} | {count(int(ctx['valid'].readmitted_30d.sum()))} |
| Test (untouched until the end) | {ctx['periods']['test']} | {len(ctx['test'])} | {count(int(ctx['test'].readmitted_30d.sum()))} |

Features ({len(FEATURES)}): {', '.join(f'`{f}`' for f in FEATURES)}.

## Model
Two candidates were trained on the training window and compared on the validation window by AUROC:

| Candidate | Validation AUROC |
|---|---|
{cands}

Chosen: **{ctx['chosen']}**. Rule: keep the simpler logistic regression unless gradient boosting is better by more
than 0.02 on validation. With validation windows this small, that difference can be chance. The chosen model was
then refitted on training plus validation data and scored once on the test window.

## Performance on the test window
| Measure | Value | What it means |
|---|---|---|
| AUROC | {m['test_auroc']:.3f} (95% CI {m['test_auroc_ci_low']:.3f} to {m['test_auroc_ci_high']:.3f}) | 0.5 is chance, 1.0 is perfect ranking |
| Average precision | {m['test_auprc']:.3f} | compare with the readmission rate, {pct(m['test_base_rate'])} |
| Brier score | {m['test_brier']:.3f} | mean squared error of the risk; lower is better |
| Calibration slope / intercept | {m['test_calibration_slope']:.2f} / {m['test_calibration_intercept']:.2f} | 1 and 0 are perfect |
| Mean predicted vs observed rate | {pct(m['test_mean_predicted'])} vs {pct(m['test_base_rate'])} | calibration in the large |
| Flag rule (risk at or above {m['flag_threshold']:.3f}) | flags {pct(m['test_flagged_share'])} of discharges | threshold set on training data, before the test |
| Sensitivity at the flag | {pct(m['test_sensitivity'])} | share of readmissions that were flagged |
| Positive predictive value at the flag | {pct(m['test_ppv'])} | share of flagged discharges readmitted |

## Fairness: the same measures by group (test window)
Counts under {MIN_CELL} are shown as "<{MIN_CELL}". AUROC and sensitivity need at least {MIN_EVENTS} readmissions and
{MIN_EVENTS} non-readmissions in the group.

| Group | Value | Stays | Readmitted | Observed rate | Mean predicted | Flagged | AUROC | Sensitivity |
|---|---|---|---|---|---|---|---|---|
{sub_rows}

## Limitations and risks
- Synthetic data: readmissions in the demo data are close to random, so near-chance accuracy is expected.
- Small sample: the test window holds {len(ctx['test'])} stays, so the confidence interval is wide and most groups are too
  small to measure. Re-evaluate on real data before any approval.
- Excluded groups: performance is unknown for patients who refused research use and for restricted stays
  (HIV, mental health, substance use). The label also misses readmissions to restricted services and to other
  hospitals.
- Drift: case mix, coding and discharge practice change. Monitor monthly and retrain when calibration slips.

## Reproducibility
MLflow run `{ctx['run_id']}`, registered model `{MODEL_NAME}` version {ctx['version']}. Training-set stay keys:
`training_stays.csv` in the run (keys only, no clinical data, so a stay whose patient later withdraws consent drops
out on retraining). Data digest `{ctx['digest']}`. Code `train.py` sha256 `{ctx['code_sha']}`.
scikit-learn {sklearn.__version__}, pandas {pd.__version__}, numpy {np.__version__}, MLflow {mlflow.__version__}.

## Approval
Not yet approved. Approval copies this version into `readmission_30d_production` as `champion` and records who approved it and why
(ml/README.md). Approver, date and decision: _pending_.
"""


def main():
    rng = np.random.default_rng(SEED)
    df = load()
    flow = read_sql("select step, description, stays from ml.readmission_cohort_flow order by step")
    train, valid, test = split(df)
    periods = {k: f"{v.discharge_month.min():%b %Y} to {v.discharge_month.max():%b %Y}"
               for k, v in {"train": train, "valid": valid, "test": test}.items()}
    print(f"rows: train {len(train)}, validation {len(valid)}, test {len(test)}")

    valid_scores = {}
    for name, make in CANDIDATES.items():
        valid_scores[name] = auroc(valid["readmitted_30d"], make().fit(train[FEATURES], train["readmitted_30d"])
                                   .predict_proba(valid[FEATURES])[:, 1])
    chosen = ("gradient_boosting" if valid_scores["gradient_boosting"] > valid_scores["logistic_regression"] + 0.02
              else "logistic_regression")

    fit_data = pd.concat([train, valid])
    model = CANDIDATES[chosen]().fit(fit_data[FEATURES], fit_data["readmitted_30d"])
    threshold = float(np.quantile(model.predict_proba(fit_data[FEATURES])[:, 1], 1 - FLAG_SHARE))
    y, p = test["readmitted_30d"].to_numpy(), model.predict_proba(test[FEATURES])[:, 1]
    flagged = p >= threshold
    lo, hi = bootstrap_ci(y, p, rng)
    slope, intercept = calibration(y, p)
    metrics = {
        "test_auroc": auroc(y, p), "test_auroc_ci_low": lo, "test_auroc_ci_high": hi,
        "test_auprc": average_precision_score(y, p), "test_base_rate": y.mean(), "test_brier": brier_score_loss(y, p),
        "test_calibration_slope": slope, "test_calibration_intercept": intercept, "test_mean_predicted": p.mean(),
        "flag_threshold": threshold, "test_flagged_share": flagged.mean(),
        "test_sensitivity": flagged[y == 1].mean() if y.sum() else float("nan"),
        "test_ppv": y[flagged].mean() if flagged.any() else float("nan"),
        **{f"valid_auroc_{k}": v for k, v in valid_scores.items()},
    }
    subgroups = subgroup_table(test, p, threshold)

    digest = hashlib.sha256(pd.util.hash_pandas_object(df[["stay_key"] + FEATURES + ["readmitted_30d"]], index=False)
                            .to_numpy().tobytes()).hexdigest()[:16]
    code_sha = hashlib.sha256(open(__file__, "rb").read()).hexdigest()[:16]
    stays = pd.concat([train.assign(split="train"), valid.assign(split="validation"), test.assign(split="test")])[["stay_key", "split"]]

    mlflow.set_experiment(EXPERIMENT)
    with mlflow.start_run(run_name=f"train-{dt.date.today():%Y-%m-%d}") as run:
        mlflow.set_tags({"model": MODEL_NAME, "data": "synthetic demo", "approval_status": "pending"})
        mlflow.log_params({"chosen_model": chosen, "features": ",".join(FEATURES), "test_months": TEST_MONTHS,
                           "valid_months": VALID_MONTHS, "flag_share": FLAG_SHARE, "seed": SEED,
                           "train_period": periods["train"], "valid_period": periods["valid"],
                           "test_period": periods["test"], "data_digest": digest, "code_sha256": code_sha})
        mlflow.log_metrics({k: float(v) for k, v in metrics.items() if not np.isnan(v)})
        mlflow.log_input(mlflow.data.from_pandas(df[FEATURES + ["readmitted_30d"]], name="ml.readmission_features",
                                                 targets="readmitted_30d", digest=digest), context="training")
        mlflow.log_text(stays.to_csv(index=False), "training_stays.csv")
        mlflow.log_text(subgroups.to_csv(index=False), "subgroups.csv")
        mlflow.log_figure(calibration_plot(y, p), "calibration.png")
        info = mlflow.sklearn.log_model(
            model, name="model", registered_model_name=MODEL_NAME, skops_trusted_types=SKOPS_TRUSTED[chosen],
            signature=infer_signature(fit_data[FEATURES].head(50), model.predict_proba(fit_data[FEATURES].head(50))[:, 1]),
        )
        client = MlflowClient()
        version = info.registered_model_version
        card = model_card({"version": version, "trained_on": f"{dt.date.today():%d %B %Y}", "metrics": metrics,
                           "flow": flow, "subgroups": subgroups, "train": train, "valid": valid, "test": test,
                           "periods": periods, "valid_scores": valid_scores, "chosen": chosen, "run_id": run.info.run_id,
                           "digest": digest, "code_sha": code_sha})
        mlflow.log_text(card, "model_card.md")

    client.update_registered_model(MODEL_NAME, description=(
        "30-day readmission risk at discharge, from ml.readmission_features. Aliases: `candidate` is the newest "
        "trained version. Approved versions are copied to readmission_30d_production, alias `champion` (ml/README.md)."))
    # The registry caps descriptions at 5,000 characters: keep a summary there; the full card is in the run.
    client.update_model_version(MODEL_NAME, version, description=(
        f"Candidate, not approved. Trained {dt.date.today():%d %b %Y} on synthetic demo data. {chosen}; test AUROC "
        f"{metrics['test_auroc']:.3f} (95% CI {lo:.3f} to {hi:.3f}), {len(test)} stays ({periods['test']}). "
        f"Full model card: model_card.md in run {run.info.run_id}."))
    client.set_model_version_tag(MODEL_NAME, version, "approval_status", "pending")
    client.set_model_version_tag(MODEL_NAME, version, "data_digest", digest)
    client.set_registered_model_alias(MODEL_NAME, "candidate", version)

    print(f"chosen: {chosen} (validation AUROC " + ", ".join(f"{k} {v:.3f}" for k, v in valid_scores.items()) + ")")
    print(f"test AUROC {metrics['test_auroc']:.3f} (95% CI {lo:.3f}-{hi:.3f}), AUPRC {metrics['test_auprc']:.3f} "
          f"vs base rate {metrics['test_base_rate']:.3f}, Brier {metrics['test_brier']:.3f}, "
          f"calibration slope {slope:.2f}, sensitivity at flag {pct(metrics['test_sensitivity'])}")
    print(f"registered {MODEL_NAME} version {version} as 'candidate' (run {run.info.run_id})")


if __name__ == "__main__":
    main()
