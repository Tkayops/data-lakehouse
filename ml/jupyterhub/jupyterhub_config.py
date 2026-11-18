"""JupyterHub for the HDW data science workbench (compose/ml.yml).

Sign-in
  HDW_AUTH_MODE=oidc (production): Keycloak realm `hdw`, client `jupyterhub`. Only users with the realm role
  data_scientist get in; data_engineer users are hub admins.
  HDW_AUTH_MODE=dev (laptop): one local account, `scientist`, with the password JUPYTERHUB_DEV_PASSWORD.

Each user gets a Unix account and home directory in this container, and signs in to the warehouse and MLflow as
themselves: a data engineer sets up both logins with scripts/add-ml-user.sh (kept in the hub's state volume, see
people.py); until then the notebook server does not start. The warehouse login is a member of hdw_ml (schemas ml and
mart, read-only), so pgAudit and MLflow record the person, not a shared account. Notebooks see only the hdw-ml network:
the warehouse and MLflow. Kafka, the API, OPA, object storage and
the source systems are not reachable from here.
"""

import os
import pwd
import shutil
import subprocess
import sys
from urllib.parse import quote

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import people  # noqa: E402

c = get_config()  # noqa: F821 (provided by JupyterHub)

MODE = os.environ.get("HDW_AUTH_MODE", "dev")
STATE = "/srv/jupyterhub/state"
PUBLIC_URL = os.environ.get("JUPYTERHUB_PUBLIC_URL", "http://localhost:8888").rstrip("/")

c.JupyterHub.bind_url = "http://:8000"
c.JupyterHub.db_url = f"sqlite:///{STATE}/jupyterhub.sqlite"
c.JupyterHub.cookie_secret_file = f"{STATE}/jupyterhub_cookie_secret"
c.ConfigurableHTTPProxy.pid_file = f"{STATE}/jupyterhub-proxy.pid"

# useradd accepts names like dev.data_scientist; Debian's adduser rejects the dot.
c.LocalAuthenticator.add_user_cmd = ["useradd", "--create-home", "--shell", "/bin/bash"]

if MODE == "oidc":
    from oauthenticator.generic import GenericOAuthenticator, LocalGenericOAuthenticator

    class KeycloakLocalAuthenticator(LocalGenericOAuthenticator):
        """Creates a Unix account for each user at first sign-in, but decides access from the Keycloak roles.
        LocalAuthenticator's own check reads allowed_groups as Unix groups, which do not exist before that first
        sign-in, so every login failed (found by the end-to-end test, 17 Nov 2026)."""

        async def check_allowed(self, username, auth_model=None):
            return await GenericOAuthenticator.check_allowed(self, username, auth_model)

    browser = os.environ.get("HDW_KEYCLOAK_PUBLIC_URL", "http://localhost:8080").rstrip("/")
    oidc = "/realms/hdw/protocol/openid-connect"
    c.JupyterHub.authenticator_class = KeycloakLocalAuthenticator
    a = c.LocalGenericOAuthenticator
    a.client_id = "jupyterhub"
    a.client_secret = os.environ["JUPYTERHUB_OAUTH_CLIENT_SECRET"]
    a.oauth_callback_url = f"{PUBLIC_URL}/hub/oauth_callback"
    a.authorize_url = f"{browser}{oidc}/auth"            # the browser goes here
    a.token_url = f"http://keycloak:8080{oidc}/token"     # the hub calls these directly
    a.userdata_url = f"http://keycloak:8080{oidc}/userinfo"
    a.scope = ["openid", "profile", "email"]
    a.username_claim = "preferred_username"
    # realm_roles is added to userinfo by the client's mapper (identity/keycloak/hdw-realm.json).
    a.manage_groups = True
    a.auth_state_groups_key = "oauth_user.realm_roles"
    a.allowed_groups = {"data_scientist"}
    a.admin_groups = {"data_engineer"}
    a.create_system_users = True
else:
    from jupyterhub.authenticators.shared import SharedPasswordAuthenticator

    c.JupyterHub.authenticator_class = SharedPasswordAuthenticator
    c.SharedPasswordAuthenticator.user_password = os.environ["JUPYTERHUB_DEV_PASSWORD"]
    c.Authenticator.allowed_users = {"scientist"}
    try:
        pwd.getpwnam("scientist")
    except KeyError:
        subprocess.run(["useradd", "--create-home", "--shell", "/bin/bash", "scientist"], check=True)

# Notebook servers ----------------------------------------------------------------------------------
c.JupyterHub.spawner_class = "localprocess"
c.Spawner.default_url = "/lab"
c.Spawner.notebook_dir = "~"
c.Spawner.start_timeout = 120
c.Spawner.http_timeout = 60
c.Spawner.environment = {
    # HDW_ML_DSN and the MLflow login are each person's own: set in personal_logins() below.
    "MLFLOW_TRACKING_URI": "http://mlflow:5000",
    "PYTHONPATH": "/srv/ml/lib",
    "MLFLOW_DISABLE_TELEMETRY": "true",
    "DO_NOT_TRACK": "true",
    "GIT_PYTHON_REFRESH": "quiet",
    # Artifacts go through the MLflow server: this network cannot reach object storage for presigned transfers.
    "MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD": "false",
    "MLFLOW_ENABLE_PROXY_MULTIPART_UPLOAD": "false",
    # Shows up in pg_stat_activity and the warehouse logs, so queries can be traced to a person.
    "PGAPPNAME": lambda spawner: f"jupyter:{spawner.user.name}",
}


def personal_logins(spawner):
    """The person's own warehouse and MLflow logins (scripts/add-ml-user.sh). No logins, no notebook server."""
    name = spawner.user.name
    p = people.load().get(name)
    if p is None:
        raise RuntimeError(f"{name} has no workbench logins yet: a data engineer runs scripts/add-ml-user.sh {name}")
    # A new dict: the configured one may be shared between users' spawners.
    spawner.environment = {**spawner.environment,
        "HDW_ML_DSN": f"postgresql://{quote(p['db_role'], safe='')}:{quote(p['db_password'], safe='')}@warehouse:5432/hdw",
        # MLflow as themselves: reads everything, creates and runs their own experiments; cannot approve models.
        "MLFLOW_TRACKING_USERNAME": name,
        "MLFLOW_TRACKING_PASSWORD": p["mlflow_password"],
    }


def copy_examples(spawner):
    """Give each user a copy of the example notebooks on first start (theirs to edit)."""
    user = pwd.getpwnam(spawner.user.name)
    dest = os.path.join(user.pw_dir, "examples")
    if os.path.exists(dest):
        return
    shutil.copytree("/srv/ml/notebooks", dest)
    for root, dirs, files in os.walk(dest):
        for name in [root] + [os.path.join(root, n) for n in dirs + files]:
            os.chown(name, user.pw_uid, user.pw_gid)
            os.chmod(name, 0o700 if os.path.isdir(name) else 0o600)


def pre_spawn(spawner):
    personal_logins(spawner)
    copy_examples(spawner)


c.Spawner.pre_spawn_hook = pre_spawn

# Stop notebook servers idle for an hour, to keep memory free on the shared server.
c.JupyterHub.load_roles = [{
    "name": "idle-culler",
    "scopes": ["list:users", "read:users:activity", "read:servers", "delete:servers"],
    "services": ["idle-culler"],
}]
c.JupyterHub.services = [{
    "name": "idle-culler",
    "command": [sys.executable, "-m", "jupyterhub_idle_culler", "--timeout=3600"],
}]
