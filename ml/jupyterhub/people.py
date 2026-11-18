"""The workbench's people: each data scientist's own warehouse login and MLflow login (checklist 1.12).

Kept in the hub's state volume (/srv/jupyterhub/state/people.json, root only), never in the repository or .env.
scripts/add-ml-user.sh and scripts/remove-ml-user.sh call this inside the jupyterhub container; jupyterhub_config.py
reads it when a notebook server starts. Secrets arrive on stdin and are never printed.

    python3 people.py add NAME        (stdin: {"db_role": ..., "db_password": ..., "mlflow_password": ...})
    python3 people.py remove NAME
    python3 people.py list
"""
import json
import os
import sys

PATH = "/srv/jupyterhub/state/people.json"


def load() -> dict:
    try:
        with open(PATH) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def save(people: dict):
    tmp = PATH + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(people, f, indent=1, sort_keys=True)
    os.replace(tmp, PATH)


def main(argv):
    people = load()
    if argv[:1] == ["add"] and len(argv) == 2:
        creds = json.load(sys.stdin)
        people[argv[1]] = {k: creds[k] for k in ("db_role", "db_password", "mlflow_password")} | {"added": creds.get("added")}
        save(people)
        print(f"workbench: {argv[1]} can start a notebook server")
    elif argv[:1] == ["remove"] and len(argv) == 2:
        if people.pop(argv[1], None) is None:
            print(f"workbench: {argv[1]} was not set up")
        save(people)
        print(f"workbench: {argv[1]} can no longer start a notebook server")
    elif argv == ["list"]:
        for name, p in sorted(people.items()):
            print(f"{name}\t{p['db_role']}\tadded {p.get('added') or '?'}")
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
