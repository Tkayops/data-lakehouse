"""MLflow users and permissions (service mlflow-init, after MLflow starts). Idempotent; prints no secret.

Users (passwords from .env):
  trainer    the training job: edits experiment readmission-30d and registers versions of readmission_30d
  approver   the person who approves: the only user who can change readmission_30d_production, where an approved
             version is copied and given the alias `champion` (ml/readmission/approve.py)
  api        the Data API: reads the approved model to score stays (POST /fhir/Encounter/{id}/$readmission-risk)
  monitor    the drift job (ml/monitoring/drift.py): reads models, writes experiment readmission-30d-monitoring
  admin      everything (MLflow's built-in admin)

Data scientists each have their own user, named as in JupyterHub (scripts/add-ml-user.sh calls this script):
reads everything (the default permission), creates and runs their own experiments, cannot approve.
    python bootstrap_users.py --person NAME            (password on stdin)
    python bootstrap_users.py --remove-person NAME

MLflow's permissions are per model: editing a model covers both registering versions and setting aliases. So the
trainer's model and the approved model are separate, and the trainer cannot make anything champion.
"""
import os
import sys
import time

import requests

URL = os.environ.get("MLFLOW_URL", "http://mlflow:5000").rstrip("/")
ADMIN = ("admin", os.environ["MLFLOW_AUTH_ADMIN_PASSWORD"])
USERS = {"trainer": "MLFLOW_TRAINER_PASSWORD", "approver": "MLFLOW_APPROVER_PASSWORD",
         "api": "MLFLOW_API_PASSWORD", "monitor": "MLFLOW_MONITOR_PASSWORD"}
CANDIDATES, PRODUCTION, EXPERIMENT = "readmission_30d", "readmission_30d_production", "readmission-30d"
MONITORING = "readmission-30d-monitoring"
GRANTS = [  # (user, resource type, resource, permission)
    ("trainer", "experiment", EXPERIMENT, "EDIT"),
    ("trainer", "registered_model", CANDIDATES, "EDIT"),
    ("approver", "registered_model", CANDIDATES, "EDIT"),      # tags the version it approves
    ("approver", "registered_model", PRODUCTION, "MANAGE"),
    ("monitor", "experiment", MONITORING, "EDIT"),
]


def call(method, path, **kw):
    r = requests.request(method, f"{URL}{path}", auth=ADMIN, timeout=30, **kw)
    return r


def wait():
    for _ in range(60):
        try:
            if requests.get(f"{URL}/health", timeout=5).status_code == 200:
                return
        except requests.RequestException:
            pass
        time.sleep(5)
    sys.exit("mlflow-init: MLflow did not answer")


def grant_permission(user, rtype, rid, permission):
    grant = {"username": user, "resource_type": rtype, "resource_id": rid}
    current = call("GET", "/api/3.0/mlflow/users/permissions/get", params=grant).json().get("permission")
    if current == permission:
        return
    r = call("POST", "/api/3.0/mlflow/users/permissions/grant", json={**grant, "permission": permission})
    if r.status_code == 400 and "RESOURCE_ALREADY_EXISTS" in r.text:  # a different level: replace it
        call("POST", "/api/3.0/mlflow/users/permissions/revoke", json=grant).raise_for_status()
        r = call("POST", "/api/3.0/mlflow/users/permissions/grant", json={**grant, "permission": permission})
    r.raise_for_status()


def experiment_id(name):
    r = call("GET", "/api/2.0/mlflow/experiments/get-by-name", params={"experiment_name": name})
    if r.status_code == 404:
        r = call("POST", "/api/2.0/mlflow/experiments/create", json={"name": name})
        r.raise_for_status()
        return r.json()["experiment_id"]
    r.raise_for_status()
    return r.json()["experiment"]["experiment_id"]


def main():
    wait()
    for user, var in USERS.items():
        password = os.environ[var]
        r = call("POST", "/api/2.0/mlflow/users/create", json={"username": user, "password": password})
        if r.status_code == 200:
            print(f"mlflow-init: user {user} created")
        else:  # exists: keep its password in line with .env
            r = call("PATCH", "/api/2.0/mlflow/users/update-password", json={"username": user, "password": password})
            r.raise_for_status()

    for name in (CANDIDATES, PRODUCTION):
        if call("GET", "/api/2.0/mlflow/registered-models/get", params={"name": name}).status_code == 404:
            call("POST", "/api/2.0/mlflow/registered-models/create", json={"name": name}).raise_for_status()
            print(f"mlflow-init: registered model {name} created")
    call("PATCH", "/api/2.0/mlflow/registered-models/update", json={
        "name": PRODUCTION, "description": "Approved versions of the 30-day readmission model. Only the approver can "
        "change this model; ml/readmission/approve.py copies a pending version of readmission_30d here and makes it `champion`."})
    experiment_ids = {}
    for name in (EXPERIMENT, MONITORING):
        r = call("GET", "/api/2.0/mlflow/experiments/get-by-name", params={"experiment_name": name})
        if r.status_code == 404:
            r = call("POST", "/api/2.0/mlflow/experiments/create", json={"name": name})
            r.raise_for_status()
            experiment_ids[name] = r.json()["experiment_id"]
            print(f"mlflow-init: experiment {name} created")
        else:
            r.raise_for_status()
            experiment_ids[name] = r.json()["experiment"]["experiment_id"]

    for user, rtype, resource, permission in GRANTS:
        grant_permission(user, rtype, experiment_ids[resource] if rtype == "experiment" else resource, permission)
    print(f"mlflow-init: users {', '.join(USERS)} and {len(GRANTS)} grants are in place")


def person(args):
    """Creates (or sets the password of) one data scientist's user, or deletes it."""
    wait()
    name = args[1]
    if name in USERS or name == "admin":
        sys.exit(f"mlflow-init: {name} is a service user, not a person")
    if args[0] == "--remove-person":
        r = call("DELETE", "/api/2.0/mlflow/users/delete", json={"username": name})
        print(f"mlflow-init: user {name} " + ("deleted" if r.status_code == 200 else f"not deleted ({r.status_code})"))
        return
    password = sys.stdin.readline().strip()
    if len(password) < 16:
        sys.exit("mlflow-init: expected a password of 16 or more characters on stdin")
    r = call("POST", "/api/2.0/mlflow/users/create", json={"username": name, "password": password})
    if r.status_code != 200:
        call("PATCH", "/api/2.0/mlflow/users/update-password", json={"username": name, "password": password}).raise_for_status()
    # Their own experiment, notebooks/<name> (the example notebook logs there): theirs to manage.
    grant_permission(name, "experiment", experiment_id(f"notebooks/{name}"), "MANAGE")
    print(f"mlflow-init: user {name} " + ("created" if r.status_code == 200 else "already existed; password replaced")
          + f", manages experiment notebooks/{name}")


if __name__ == "__main__":
    if sys.argv[1:2] in (["--person"], ["--remove-person"]) and len(sys.argv) == 3:
        person(sys.argv[1:])
    else:
        main()
