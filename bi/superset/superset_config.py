"""Superset configuration for the HDW BI profile.

Mounted read-only at /app/pythonpath (SUPERSET_CONFIG_PATH points here). Every secret comes from
the environment; see compose/bi.yml and bi/superset/README.md.

- Metadata DB: the `superset` database on meta-db.
- Cache + SQL Lab results backend: Valkey (redis://valkey:6379/1 by default).
- Login: Keycloak realm `hdw`, client `superset`. Realm roles map to Superset roles on every login.
"""

from __future__ import annotations

import logging
import os
from datetime import timedelta
from urllib.parse import quote, urlparse

from cachelib.redis import RedisCache
from flask_appbuilder.const import AUTH_OAUTH
from superset.security import SupersetSecurityManager

log = logging.getLogger(__name__)


def _env(name: str, default: str | None = None) -> str | None:
    value = os.environ.get(name)
    return value if value not in (None, "") else default


def _require(name: str) -> str:
    value = _env(name)
    if value is None:
        raise RuntimeError(f"superset_config: environment variable {name} is required")
    return value


def _bool(name: str, default: bool) -> bool:
    value = _env(name)
    return default if value is None else value.strip().lower() in ("1", "true", "yes", "on")


# ---------------------------------------------------------------------------------------------
# Core
# ---------------------------------------------------------------------------------------------
SECRET_KEY = _require("SUPERSET_SECRET_KEY")

SQLALCHEMY_DATABASE_URI = _env("SUPERSET_META_DB_URI") or (
    "postgresql+psycopg2://{user}:{password}@{host}:{port}/{name}".format(
        user=quote(_env("SUPERSET_META_DB_USER", "superset"), safe=""),
        password=quote(_require("SUPERSET_META_DB_PASSWORD"), safe=""),
        host=_env("SUPERSET_META_DB_HOST", "meta-db"),
        port=_env("SUPERSET_META_DB_PORT", "5432"),
        name=_env("SUPERSET_META_DB_NAME", "superset"),
    )
)
SQLALCHEMY_TRACK_MODIFICATIONS = False

# ---------------------------------------------------------------------------------------------
# Cache and results backend on Valkey (Redis protocol)
# ---------------------------------------------------------------------------------------------
CACHE_REDIS_URL = _env("SUPERSET_CACHE_REDIS_URL", "redis://valkey:6379/1")
_redis = urlparse(CACHE_REDIS_URL)

CACHE_CONFIG = {
    "CACHE_TYPE": "RedisCache",
    "CACHE_REDIS_URL": CACHE_REDIS_URL,
    "CACHE_KEY_PREFIX": "superset_meta_",
    "CACHE_DEFAULT_TIMEOUT": int(timedelta(minutes=10).total_seconds()),
}
DATA_CACHE_CONFIG = {
    "CACHE_TYPE": "RedisCache",
    "CACHE_REDIS_URL": CACHE_REDIS_URL,
    "CACHE_KEY_PREFIX": "superset_data_",
    "CACHE_DEFAULT_TIMEOUT": int(timedelta(hours=1).total_seconds()),
}
# FILTER_STATE_CACHE_CONFIG / EXPLORE_FORM_DATA_CACHE_CONFIG keep Superset's default (metastore):
# dashboard permalinks and filter state must survive a Valkey restart.

RESULTS_BACKEND = RedisCache(
    host=_redis.hostname or "valkey",
    port=_redis.port or 6379,
    db=int((_redis.path or "/1").lstrip("/") or 1),
    password=_redis.password,
    key_prefix="superset_results_",
    default_timeout=int(timedelta(hours=24).total_seconds()),
)

# Login rate limiting (flask-limiter) shares Valkey instead of per-worker memory.
RATELIMIT_STORAGE_URI = CACHE_REDIS_URL

# ---------------------------------------------------------------------------------------------
# Feature flags
# ---------------------------------------------------------------------------------------------
FEATURE_FLAGS = {
    # Dashboards can be restricted to Superset roles (and therefore to Keycloak realm roles).
    "DASHBOARD_RBAC": True,
    # Left off on purpose: global async queries need Celery workers, a dedicated
    # GLOBAL_ASYNC_QUERIES_JWT_SECRET and a polling/websocket transport, none of which this
    # profile runs. Enabling the flag without them breaks chart loading.
    "GLOBAL_ASYNC_QUERIES": False,
    # Jinja in SQL is a common injection path; keep it off unless a reviewed use case needs it.
    "ENABLE_TEMPLATE_PROCESSING": False,
}

# ---------------------------------------------------------------------------------------------
# Authentication: Keycloak (OIDC authorization code + PKCE)
# ---------------------------------------------------------------------------------------------
AUTH_TYPE = AUTH_OAUTH

KEYCLOAK_PUBLIC_URL = _env("KEYCLOAK_PUBLIC_URL", "http://localhost:8080").rstrip("/")  # browser
KEYCLOAK_INTERNAL_URL = _env("KEYCLOAK_INTERNAL_URL", "http://keycloak:8080").rstrip("/")  # server
KEYCLOAK_REALM = _env("KEYCLOAK_REALM", "hdw")
_oidc_public = f"{KEYCLOAK_PUBLIC_URL}/realms/{KEYCLOAK_REALM}/protocol/openid-connect"
_oidc_internal = f"{KEYCLOAK_INTERNAL_URL}/realms/{KEYCLOAK_REALM}/protocol/openid-connect"

OAUTH_PROVIDERS = [
    {
        "name": "keycloak",
        "icon": "fa-key",
        "token_key": "access_token",
        "remote_app": {
            "client_id": _env("SUPERSET_OIDC_CLIENT_ID", "superset"),
            "client_secret": _require("SUPERSET_OIDC_CLIENT_SECRET"),
            "api_base_url": f"{_oidc_internal}/",
            "authorize_url": f"{_oidc_public}/auth",
            "access_token_url": f"{_oidc_internal}/token",
            "jwks_uri": f"{_oidc_internal}/certs",
            # Keycloak issues every token with the public hostname (KC_HOSTNAME).
            "issuer": f"{KEYCLOAK_PUBLIC_URL}/realms/{KEYCLOAK_REALM}",
            "client_kwargs": {"scope": "openid profile email", "code_challenge_method": "S256"},
        },
    }
]

# Keycloak realm role -> Superset roles. Gamma gives the dashboard/chart UI; the hdw_* roles carry
# the dataset and dashboard grants (created empty by bootstrap.py; grant them in Superset).
AUTH_ROLES_MAPPING = {
    "executive": ["Gamma", "hdw_executive"],
    "finance_analyst": ["Gamma", "hdw_finance"],
    "sales_analyst": ["Gamma", "hdw_sales"],
    "procurement_officer": ["Gamma", "hdw_procurement"],
    # Administers Superset itself (still sees only what the hdw_bi connection can read).
    "data_engineer": ["Admin"],
    # Reads the full held-back rows (separate connection, migration 050). Assign in Keycloak to chosen people only.
    "data_quality": ["Gamma", "hdw_data_quality"],
}
HDW_SUPERSET_ROLES = sorted(
    {r for roles in AUTH_ROLES_MAPPING.values() for r in roles if r.startswith("hdw_")}
)
AUTH_ROLES_SYNC_AT_LOGIN = True  # Keycloak is the source of truth; manual role edits are reset
AUTH_USER_REGISTRATION = True  # create the Superset user on first login...
AUTH_USER_REGISTRATION_ROLE = "Public"  # ...with no extra rights beyond the mapped roles
REALM_ROLES_CLAIM = "realm_roles"  # userinfo claim added by the `superset` client's mapper


class HdwSecurityManager(SupersetSecurityManager):
    """Reads realm roles from Keycloak userinfo and refuses users without a mapped role."""

    def get_oauth_user_info(self, provider, resp):  # noqa: D401 - FAB hook
        if provider != "keycloak":
            return super().get_oauth_user_info(provider, resp)
        me = self.oauth_remotes[provider].get("userinfo")
        me.raise_for_status()
        data = me.json()
        roles = data.get(REALM_ROLES_CLAIM) or []
        if isinstance(roles, str):
            roles = [roles]
        return {
            "username": data.get("preferred_username", ""),
            "first_name": data.get("given_name", ""),
            "last_name": data.get("family_name", ""),
            "email": data.get("email", ""),
            "role_keys": [r for r in roles if r in AUTH_ROLES_MAPPING],
        }

    def auth_user_oauth(self, userinfo):
        if not userinfo.get("role_keys"):
            log.warning(
                "Superset login refused for %r: no realm role in %s",
                userinfo.get("username"),
                sorted(AUTH_ROLES_MAPPING),
            )
            return None
        return super().auth_user_oauth(userinfo)


CUSTOM_SECURITY_MANAGER = HdwSecurityManager

# ---------------------------------------------------------------------------------------------
# Web security
# ---------------------------------------------------------------------------------------------
PUBLIC_ROLE_LIKE = None  # anonymous users get nothing
WTF_CSRF_ENABLED = True
TALISMAN_ENABLED = True
PREVENT_UNSAFE_DB_CONNECTIONS = True
SESSION_COOKIE_HTTPONLY = True
SESSION_COOKIE_SAMESITE = "Lax"
SESSION_COOKIE_SECURE = _bool("SUPERSET_SESSION_COOKIE_SECURE", False)  # true behind TLS
PERMANENT_SESSION_LIFETIME = timedelta(hours=8)
ENABLE_PROXY_FIX = _bool("SUPERSET_ENABLE_PROXY_FIX", False)  # true behind a reverse proxy

# Query guard rails for the mart connection.
ROW_LIMIT = 50000
SQL_MAX_ROW = 100000
SQLLAB_TIMEOUT = int(timedelta(seconds=60).total_seconds())
