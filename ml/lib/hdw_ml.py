"""Helpers shared by notebooks and training jobs (on PYTHONPATH in the workbench image).

    from hdw_ml import read_sql
    df = read_sql("select * from ml.readmission_features where label_complete")

Connects as hdw_ml, which can read the ml and mart schemas only, read-only.
"""

import os
from functools import lru_cache

import pandas as pd
import sqlalchemy as sa


@lru_cache(maxsize=1)
def engine() -> sa.Engine:
    dsn = os.environ["HDW_ML_DSN"]
    url = sa.engine.make_url(dsn.replace("postgresql://", "postgresql+psycopg://", 1))
    app = os.environ.get("PGAPPNAME", "hdw-ml")
    return sa.create_engine(url, connect_args={"application_name": app}, pool_pre_ping=True)


def read_sql(sql: str, **params) -> pd.DataFrame:
    """Run a read-only query against the warehouse and return a DataFrame."""
    with engine().connect() as conn:
        return pd.read_sql(sa.text(sql), conn, params=params or None)
