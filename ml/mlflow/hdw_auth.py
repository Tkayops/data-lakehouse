"""MLflow sign-in for the platform (authorization_function in ml/mlflow/entrypoint.sh).

People reach MLflow through oauth2-proxy (service mlflow-proxy), which signs them in with Keycloak and passes their
access token on (X-Forwarded-Access-Token). That token is verified here: signature against Keycloak's keys, issuer,
expiry, and that it was issued to the mlflow client. The person is then the MLflow user of their Keycloak username,
created on first sign-in with the default permission (read everything; their own experiments are theirs). A forged
header without a valid token gets nowhere, and a Keycloak user can never act as one of the service users.

Jobs, the Data API and notebooks call MLflow inside Docker with their own MLflow user and password (basic auth), as
before (ml/mlflow/bootstrap_users.py, scripts/add-ml-user.sh).
"""
import os
import secrets

import jwt
from flask import Response, request
from werkzeug.datastructures import Authorization

from mlflow.server.auth import authenticate_request_basic_auth, store

ISSUER = os.environ.get("HDW_OIDC_ISSUER", "http://localhost:8080/realms/hdw")
JWKS_URL = os.environ.get("HDW_OIDC_JWKS_URL", "http://keycloak:8080/realms/hdw/protocol/openid-connect/certs")
CLIENT = os.environ.get("HDW_MLFLOW_OIDC_CLIENT", "mlflow")
RESERVED = {"admin", "trainer", "approver", "api", "monitor"}   # service users: never a person's name here
_jwks = jwt.PyJWKClient(JWKS_URL, cache_keys=True, lifespan=3600)


def _refuse(message: str) -> Response:
    return Response(message, status=401)


def authenticate():
    token = request.headers.get("X-Forwarded-Access-Token")
    if not token:
        return authenticate_request_basic_auth()
    try:
        key = _jwks.get_signing_key_from_jwt(token).key
        claims = jwt.decode(token, key, algorithms=["RS256"], issuer=ISSUER,
                            options={"verify_aud": False, "require": ["exp", "iss", "azp"]})
    except Exception:
        return _refuse("The sign-in token is not valid.")
    if claims.get("azp") != CLIENT:
        return _refuse("The sign-in token was not issued for MLflow.")
    username = claims.get("preferred_username")
    if not username or username in RESERVED:
        return _refuse("This account cannot use MLflow.")
    if not store.has_user(username):
        # A password nobody knows: this person signs in through Keycloak only.
        store.create_user(username, secrets.token_urlsafe(32))
    return Authorization("basic", {"username": username})
