"""End-to-end check of the JupyterHub workbench, run inside the jupyterhub container (dev sign-in):

    docker compose exec -T jupyterhub python3 - < ml/tests/e2e_workbench.py

Signs in as `scientist` (set up first with scripts/add-ml-user.sh scientist), starts a notebook server, and runs code in a real kernel: the example notebook,
the hdw_ml access rules, and the network isolation of the hdw-ml network. Stops the server afterwards.
Prints results only; the password is read from the environment and never printed.
"""

import asyncio
import json
import os
import sys
import time
import uuid

import requests
from tornado.httpclient import HTTPRequest
from tornado.websocket import websocket_connect

HUB = "http://127.0.0.1:8000"
USER = "scientist"

CHECKS = r'''
import os, socket, psycopg, urllib.request
dsn = os.environ["HDW_ML_DSN"]
out = {}
with psycopg.connect(dsn) as conn:
    out["ml_rows"] = conn.execute("select count(*) from ml.readmission_features").fetchone()[0]
    out["mart_rows"] = conn.execute("select count(*) from mart.inpatient_monthly").fetchone()[0]
    out["app_name"] = conn.execute("select current_setting('application_name')").fetchone()[0]
    out["read_only"] = conn.execute("show default_transaction_read_only").fetchone()[0]
    out["db_login"] = conn.execute("select current_user").fetchone()[0]  # the person's own, not hdw_ml
for table in ["core.patient", "clinical_inpatient.admission", "governance.consent", "audit.audit_event", "staging.ehr_patients"]:
    try:
        with psycopg.connect(dsn) as conn:
            conn.execute(f"select 1 from {table} limit 1")
        out[table] = "READABLE"
    except Exception as e:
        out[table] = "denied: " + str(e).splitlines()[0][:60]
for host, port in [("kafka", 9092), ("api", 8000), ("opa", 8181), ("objectstore", 8333), ("source-ehr", 5432), ("connect", 8083), ("meta-db", 5432)]:
    try:
        socket.create_connection((host, port), timeout=3).close()
        out[f"{host}:{port}"] = "REACHABLE"
    except Exception as e:
        out[f"{host}:{port}"] = "unreachable (" + type(e).__name__ + ")"
out["mlflow"] = urllib.request.urlopen("http://mlflow:5000/health", timeout=5).status
import mlflow
out["mlflow_login"] = os.environ["MLFLOW_TRACKING_USERNAME"]
out["mlflow_experiments_visible"] = len(mlflow.MlflowClient().search_experiments())
print("CHECKS " + __import__("json").dumps(out))
'''


async def run_cells(ws_url, token, cells):
    req = HTTPRequest(ws_url, headers={"Authorization": f"token {token}"})
    ws = await websocket_connect(req)
    session = uuid.uuid4().hex
    results = []
    for src in cells:
        msg_id = uuid.uuid4().hex
        ws.write_message(json.dumps({
            "header": {"msg_id": msg_id, "username": USER, "session": session, "msg_type": "execute_request", "version": "5.3"},
            "parent_header": {}, "metadata": {}, "channel": "shell",
            "content": {"code": src, "silent": False, "store_history": True, "user_expressions": {}, "allow_stdin": False, "stop_on_error": True},
        }))
        text, error = [], None
        while True:
            raw = await asyncio.wait_for(ws.read_message(), timeout=180)
            m = json.loads(raw)
            if m.get("parent_header", {}).get("msg_id") != msg_id:
                continue
            t = m["msg_type"]
            if t == "stream":
                text.append(m["content"]["text"])
            elif t == "error":
                error = f'{m["content"]["ename"]}: {m["content"]["evalue"]}'
            elif t == "status" and m["content"]["execution_state"] == "idle":
                break
        results.append(("".join(text), error))
        if error:
            break
    ws.close()
    return results


def main():
    s = requests.Session()
    s.get(f"{HUB}/hub/login").raise_for_status()
    r = s.post(f"{HUB}/hub/login", data={"username": USER, "password": os.environ["JUPYTERHUB_DEV_PASSWORD"],
                                          "_xsrf": s.cookies.get("_xsrf")}, allow_redirects=False)
    assert r.status_code == 302, f"login failed: HTTP {r.status_code}"
    print("login: ok (dev sign-in)")
    # The login page's XSRF token is anonymous; JupyterHub ties a new one to the signed-in session.
    for c in [c for c in s.cookies if c.name == "_xsrf"]:
        s.cookies.clear(c.domain, c.path, c.name)
    s.get(f"{HUB}/hub/home").raise_for_status()
    xsrf = {"X-XSRFToken": s.cookies.get("_xsrf")}
    r = s.post(f"{HUB}/hub/api/users/{USER}/tokens", headers=xsrf, json={"note": "e2e check", "expires_in": 900})
    assert r.status_code == 201, f"token request: HTTP {r.status_code} {r.json().get('message')}"
    created = r.json()
    token = created["token"]
    api = {"Authorization": f"token {token}"}

    # Start from a clean server: stop one left over from an earlier run.
    if requests.get(f"{HUB}/hub/api/users/{USER}", headers=api).json()["servers"]:
        requests.delete(f"{HUB}/hub/api/users/{USER}/server", headers=api)
        for _ in range(30):
            if not requests.get(f"{HUB}/hub/api/users/{USER}", headers=api).json()["servers"]:
                break
            time.sleep(2)
    r = requests.post(f"{HUB}/hub/api/users/{USER}/server", headers=api)
    assert r.status_code in (201, 202), r.text
    try:
        check_server(api, token)
    finally:
        requests.delete(f"{HUB}/hub/api/users/{USER}/server", headers=api)
        requests.delete(f"{HUB}/hub/api/users/{USER}/tokens/{created['id']}", headers=api)
        print("notebook server: stopped")


def check_server(api, token):
    for _ in range(90):
        u = requests.get(f"{HUB}/hub/api/users/{USER}", headers=api).json()
        if u["servers"].get("", {}).get("ready"):
            break
        time.sleep(2)
    else:
        sys.exit("server did not start")
    print("notebook server: started")

    base = f"{HUB}/user/{USER}"
    contents = requests.get(f"{base}/api/contents/examples", headers=api).json()
    print("examples copied:", [c["name"] for c in contents.get("content", [])])
    kernel = requests.post(f"{base}/api/kernels", headers=api, json={"name": "python3"}).json()
    ws_url = f"ws://127.0.0.1:8000/user/{USER}/api/kernels/{kernel['id']}/channels"

    nb = json.load(open("/srv/ml/notebooks/01_readmission_features.ipynb"))
    cells = ["".join(c["source"]) for c in nb["cells"] if c["cell_type"] == "code"]
    # Make display-only cells print something checkable.
    cells = [c + "\nprint('cell ok')" for c in cells] + [CHECKS]
    results = asyncio.run(run_cells(ws_url, token, cells))
    for i, (text, error) in enumerate(results[:len(cells) - 1], 1):
        lines = [l for l in text.strip().splitlines() if l != "cell ok"]
        print(f"notebook cell {i}: {'ERROR ' + error if error else 'ok'}{' | ' + lines[-1][:120] if lines else ''}")
    if len(results) == len(cells) and not results[-1][1]:
        checks = json.loads(results[-1][0].split("CHECKS ", 1)[1])
        for k, v in checks.items():
            print(f"  {k}: {v}")
    else:
        print("checks: not run (an earlier cell failed)" if len(results) < len(cells) else f"checks: ERROR {results[-1][1]}")

    requests.delete(f"{base}/api/kernels/{kernel['id']}", headers=api)


if __name__ == "__main__":
    main()
