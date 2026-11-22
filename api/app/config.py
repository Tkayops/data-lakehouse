from functools import lru_cache

from pydantic_settings import BaseSettings


class Settings(BaseSettings):
    db_dsn: str
    db_read_dsn: str | None = None          # read replica; defaults to db_dsn
    hdw_column_key: str = ""                # decrypts national IDs (migration 022); without it they stay hidden
    opa_url: str = "http://opa:8181/v1/data/hdw/authz/decision"
    opa_timeout_s: float = 0.5
    valkey_url: str = "redis://valkey:6379/0"
    kafka_bootstrap: str = "kafka:9092"
    audit_topic: str = "hdw.audit.events"
    audit_timeout_s: float = 5.0
    auth_mode: str = "dev"                  # "dev" (HS256, for local testing) or "oidc" (Keycloak RS256)
    dev_jwt_secret: str | None = None
    dev_jwt_issuer: str = "hdw-dev"
    oidc_issuer: str | None = None          # e.g. http://keycloak:8080/realms/hdw
    oidc_jwks_url: str | None = None
    oidc_audience: str = "hdw-api"
    statement_timeout_ms: int = 30_000
    consent_cache_ttl_s: int = 60
    grant_cache_ttl_s: int = 10             # access grants (migration 040): a revoke elsewhere takes effect within this
    kpi_cache_ttl_s: int = 60
    catalogue_refresh_s: int = 300
    # Readmission risk (app/prediction.py). MLflow credentials come from MLFLOW_TRACKING_USERNAME/PASSWORD.
    mlflow_tracking_uri: str | None = None
    prediction_allow_candidate: bool = False  # dev only: score with the unapproved candidate when nothing is approved
    model_refresh_s: int = 300
    # Bulk export ($export): NDJSON files on this volume, kept export_ttl_h hours; at most this many resources a job.
    export_dir: str = "/exports"
    export_ttl_h: int = 24
    export_max_resources: int = 500_000
    export_page_size: int = 1_000
    # Audit search (profile audit-search): OpenSearch, read as a read-only user, for GET /api/v1/audit/search.
    opensearch_url: str | None = None
    opensearch_user: str = "auditor"
    opensearch_password: str = ""
    opensearch_ca: str | None = None


@lru_cache
def settings() -> Settings:
    return Settings()
