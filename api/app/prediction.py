"""The 30-day readmission model, loaded from the MLflow registry for scoring one stay at a time.

Only an approved model scores for care: the version with alias `champion` in readmission_30d_production, which only
the MLflow user `approver` can set (ml/readmission/approve.py). With PREDICTION_ALLOW_CANDIDATE=true (dev only) the
newest unapproved `candidate` of readmission_30d is used instead, and every result says it is not approved.
The API signs in to MLflow as `api`, which can only read.
"""
import asyncio
import math
import time
from dataclasses import dataclass

from starlette.concurrency import run_in_threadpool

from .config import Settings
from .errors import ApiError

PRODUCTION, CANDIDATES = "readmission_30d_production", "readmission_30d"


@dataclass
class LoadedModel:
    name: str
    version: str
    approved: bool
    threshold: float
    features: list[str]
    model: object


class ReadmissionModel:
    def __init__(self, s: Settings):
        self.s = s
        self.loaded: LoadedModel | None = None
        self.checked_at = 0.0
        self._lock = asyncio.Lock()

    def _resolve(self) -> LoadedModel:
        import mlflow
        from mlflow import MlflowClient

        mlflow.set_tracking_uri(self.s.mlflow_tracking_uri)
        client = MlflowClient()
        try:
            mv, approved = client.get_model_version_by_alias(PRODUCTION, "champion"), True
        except Exception:
            if not self.s.prediction_allow_candidate:
                raise ApiError(503, "no-model", "No approved readmission model: a version must be approved "
                                                "(ml/readmission/approve.py) before predictions are made.") from None
            mv, approved = client.get_model_version_by_alias(CANDIDATES, "candidate"), False
        if self.loaded and (self.loaded.name, self.loaded.version) == (mv.name, mv.version):
            return self.loaded
        run = client.get_run(mv.run_id)
        model = mlflow.sklearn.load_model(f"models:/{mv.name}/{mv.version}")
        return LoadedModel(mv.name, mv.version, approved, float(run.data.metrics["flag_threshold"]),
                           run.data.params["features"].split(","), model)

    async def get(self) -> LoadedModel:
        if not self.s.mlflow_tracking_uri:
            raise ApiError(503, "no-model", "Predictions are not configured (MLFLOW_TRACKING_URI is not set).")
        async with self._lock:
            if self.loaded is None or time.monotonic() - self.checked_at > self.s.model_refresh_s:
                try:
                    self.loaded = await run_in_threadpool(self._resolve)
                except ApiError:
                    raise
                except Exception as e:
                    raise ApiError(503, "no-model", f"The model registry is not reachable: {type(e).__name__}.") from None
                self.checked_at = time.monotonic()
            return self.loaded

    @staticmethod
    def _score(m: LoadedModel, row: dict) -> float:
        import pandas as pd

        # The same types as training (ml/readmission/train.py load()): numbers as floats, flags as booleans,
        # categories as objects.
        x = {}
        for f in m.features:
            v = row.get(f)
            if f.startswith("dx_"):
                x[f] = bool(v)
            elif isinstance(v, str) or f in ("sex", "admission_type", "discharge_disposition", "facility_id"):
                x[f] = v
            else:
                x[f] = math.nan if v is None else float(v)
        frame = pd.DataFrame([x], columns=m.features)
        for c in ("sex", "admission_type", "discharge_disposition", "facility_id"):
            if c in frame:
                frame[c] = frame[c].astype(object)
        return float(m.model.predict_proba(frame)[:, 1][0])

    async def score(self, m: LoadedModel, row: dict) -> float:
        return await run_in_threadpool(self._score, m, row)
