"""Builds the NiFi flow for the old bed board (migration 031) through NiFi's REST API. Runs as compose service
nifi-setup; safe to re-run: it stops and removes its process group, then builds it again. NiFi keeps the polling
position (the largest updated_at it has read) in the processor's state, so a rebuilt flow starts with a full read.

    source-ehr legacy.bed_status
      -> QueryDatabaseTableRecord, every minute: rows whose updated_at is past the last one read
      -> ExecuteSQLRecord, nightly at 02:30: the whole table (catches a change committed late with an older updated_at)
      -> PutDatabaseRecord: upsert into the warehouse's staging.legacy_bed_status (as hdw_nifi, TLS, verify-full)
      -> PublishKafka: one message per row on nifi.legacy.bed_status, keyed by bed_id; the archiver keeps them
    A row that fails to land or publish waits in its queue and is retried; nothing is dropped.

Passwords come from the environment and are stored by NiFi encrypted with NIFI_SENSITIVE_PROPS_KEY. Nothing is printed.
Properties are set by their display names, so a renamed property fails loudly here rather than being ignored.
"""
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = os.environ.get("NIFI_URL", "https://nifi:8443/nifi-api")
CTX = ssl.create_default_context(cafile=os.environ.get("NIFI_CA", "/certs/ca.crt"))
GROUP = "HDW: legacy bed board"
DRIVER = "/opt/nifi/drivers/postgresql.jar"
TS = "yyyy-MM-dd'T'HH:mm:ss.SSSXXX"
TOKEN = None


def call(method, path, body=None, form=None, ok=(200, 201)):
    headers = {"Authorization": f"Bearer {TOKEN}"} if TOKEN else {}
    data = None
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    elif body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(API + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=60) as r:
            text = r.read().decode()
            if r.status not in ok:
                raise RuntimeError(f"{method} {path}: {r.status}")
            return json.loads(text) if text and text[0] in "{[" else text
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"{method} {path}: {e.code} {e.read().decode()[:400]}") from None


def sign_in():
    global TOKEN
    for _ in range(30):
        try:
            TOKEN = call("POST", "/access/token", form={"username": "admin",
                                                        "password": os.environ["NIFI_ADMIN_PASSWORD"]})
            return
        except (RuntimeError, urllib.error.URLError):
            time.sleep(5)
    sys.exit("nifi-setup: could not sign in to NiFi")


def named(component, values):
    """Maps display names to property keys using the component's descriptors."""
    desc = component["component"].get("descriptors") or component["component"]["config"]["descriptors"]
    by_name = {d["displayName"]: k for k, d in desc.items()}
    props = {}
    for name, value in values.items():
        if name not in by_name:
            raise RuntimeError(f"{component['component']['type']}: no property {name!r}; it has {sorted(by_name)}")
        allowed = {a["allowableValue"]["displayName"]: a["allowableValue"]["value"]
                   for a in desc[by_name[name]].get("allowableValues") or []}
        props[by_name[name]] = allowed.get(value, value)   # a choice may be given by its display name
    return props


def service(pg, type_, name, values):
    cs = call("POST", f"/process-groups/{pg}/controller-services",
              {"revision": {"version": 0}, "component": {"type": type_, "name": name}})
    cs = call("PUT", f"/controller-services/{cs['id']}", {
        "revision": cs["revision"], "component": {"id": cs["id"], "properties": named(cs, values)}})
    return cs


def processor(pg, type_, name, x, y, values, schedule=None, strategy="TIMER_DRIVEN", auto=(), concurrent=1):
    p = call("POST", f"/process-groups/{pg}/processors", {
        "revision": {"version": 0}, "component": {"type": type_, "name": name, "position": {"x": x, "y": y}}})
    config = {"properties": named(p, values), "autoTerminatedRelationships": list(auto),
              "schedulingStrategy": strategy, "concurrentlySchedulableTaskCount": concurrent}
    if schedule:
        config["schedulingPeriod"] = schedule
    if strategy == "TIMER_DRIVEN" and not schedule:
        config["schedulingPeriod"] = "0 sec"
    p = call("PUT", f"/processors/{p['id']}", {"revision": p["revision"],
                                                "component": {"id": p["id"], "config": config}})
    return p


def connect(pg, src, dst, relationships):
    call("POST", f"/process-groups/{pg}/connections", {"revision": {"version": 0}, "component": {
        "source": {"id": src["id"], "groupId": pg, "type": "PROCESSOR"},
        "destination": {"id": dst["id"], "groupId": pg, "type": "PROCESSOR"},
        "selectedRelationships": relationships, "backPressureObjectThreshold": 10000,
        "backPressureDataSizeThreshold": "1 GB"}})


def remove_existing(root):
    for g in call("GET", f"/process-groups/{root}/process-groups")["processGroups"]:
        if g["component"]["name"] != GROUP:
            continue
        gid = g["id"]
        call("PUT", f"/flow/process-groups/{gid}", {"id": gid, "state": "STOPPED"})
        for i in range(30):  # a processor stops when its running task ends; one stuck past a minute is terminated
            busy = [p for p in call("GET", f"/flow/process-groups/{gid}")["processGroupFlow"]["flow"]["processors"]
                    if p["status"]["aggregateSnapshot"].get("activeThreadCount", 0)]
            if not busy:
                break
            if i == 29:
                for p in busy:
                    call("DELETE", f"/processors/{p['id']}/threads")
            time.sleep(2)
        call("PUT", f"/flow/process-groups/{gid}/controller-services", {"id": gid, "state": "DISABLED"})
        for _ in range(30):  # services disable asynchronously
            states = [c["component"]["state"] for c in
                      call("GET", f"/flow/process-groups/{gid}/controller-services")["controllerServices"]]
            if all(s == "DISABLED" for s in states):
                break
            time.sleep(2)
        call("POST", f"/process-groups/{gid}/empty-all-connections-requests", ok=(200, 201, 202))
        time.sleep(2)
        rev = call("GET", f"/process-groups/{gid}")["revision"]["version"]
        call("DELETE", f"/process-groups/{gid}?version={rev}")
        print("nifi-setup: removed the old flow", flush=True)


def main():
    sign_in()
    root = call("GET", "/flow/process-groups/root")["processGroupFlow"]["id"]
    remove_existing(root)
    pg = call("POST", f"/process-groups/{root}/process-groups", {
        "revision": {"version": 0}, "component": {"name": GROUP, "position": {"x": 0, "y": 0},
                                                  "comments": "Built by pipeline/nifi/setup_flow.py (migration 031)."}})["id"]

    source = service(pg, "org.apache.nifi.dbcp.DBCPConnectionPool", "source-ehr (read only)", {
        "Database Connection URL": "jdbc:postgresql://source-ehr:5432/source?ApplicationName=nifi",
        "Database Driver Class Name": "org.postgresql.Driver",
        "Database Driver Locations": DRIVER,
        "Validation Query": "SELECT 1",
        "Database User": "nifi_reader",
        "Password": os.environ["NIFI_SOURCE_PASSWORD"]})
    warehouse = service(pg, "org.apache.nifi.dbcp.DBCPConnectionPool", "warehouse (hdw_nifi)", {
        "Database Connection URL": "jdbc:postgresql://warehouse:5432/hdw?ApplicationName=nifi"
                                   "&sslmode=verify-full&sslrootcert=/certs/ca.crt",
        "Database Driver Class Name": "org.postgresql.Driver",
        "Database Driver Locations": DRIVER,
        "Validation Query": "SELECT 1",
        "Database User": "hdw_nifi",
        "Password": os.environ["HDW_NIFI_PASSWORD"]})
    writer = service(pg, "org.apache.nifi.json.JsonRecordSetWriter", "JSON writer", {
        "Timestamp Format": TS, "Output Grouping": "One Line Per Object"})
    reader = service(pg, "org.apache.nifi.json.JsonTreeReader", "JSON reader", {"Timestamp Format": TS})
    kafka = service(pg, "org.apache.nifi.kafka.service.Kafka3ConnectionService", "Kafka", {
        "Bootstrap Servers": "kafka:9092",
        "Security Protocol": "PLAINTEXT"})   # the Docker-network listener, as for Debezium and the archiver

    poll = processor(pg, "org.apache.nifi.processors.standard.QueryDatabaseTableRecord", "Poll changed beds", 0, 0, {
        "Database Connection Pooling Service": source["id"],
        "Database Type": "PostgreSQL",
        "Table Name": "legacy.bed_status",
        "Columns to Return": "bed_id, facility_code, ward, status, patient_no, updated_at",
        "Maximum-value Columns": "updated_at",
        "Use Avro Logical Types": "true",          # timestamps stay timestamps (else strings of milliseconds)
        "Record Writer": writer["id"]}, schedule="1 min")
    nightly = processor(pg, "org.apache.nifi.processors.standard.ExecuteSQLRecord", "Nightly full read", 440, 0, {
        "Database Connection Pooling Service": source["id"],
        "SQL Query": "SELECT bed_id, facility_code, ward, status, patient_no, updated_at FROM legacy.bed_status",
        "Use Avro Logical Types": "true",
        "Record Writer": writer["id"]}, schedule="0 30 2 * * ?", strategy="CRON_DRIVEN", auto=("failure",))
    land = processor(pg, "org.apache.nifi.processors.standard.PutDatabaseRecord", "Upsert into staging", 220, 240, {
        "Record Reader": reader["id"],
        "Database Connection Pooling Service": warehouse["id"],
        "Database Type": "PostgreSQL",
        "Statement Type": "UPSERT",
        "Schema Name": "staging",
        "Table Name": "legacy_bed_status",
        "Update Keys": "bed_id"}, auto=())
    publish = processor(pg, "org.apache.nifi.kafka.processors.PublishKafka", "Publish to Kafka", 220, 480, {
        "Kafka Connection Service": kafka["id"],
        "Topic Name": "nifi.legacy.bed_status",
        "Record Reader": reader["id"],
        "Record Writer": writer["id"],
        "Message Key Field": "bed_id",
        # At least once, like the rest of the pipeline (the archiver tells duplicates apart by offset). Kafka
        # transactions would need a transaction log the single-broker laptop setup cannot replicate.
        "Transactions Enabled": "false",
        "Delivery Guarantee": "Guarantee Replicated Delivery"}, auto=("success",))

    connect(pg, poll, land, ["success"])
    connect(pg, nightly, land, ["success"])
    connect(pg, land, publish, ["success"])
    connect(pg, land, land, ["failure", "retry"])        # wait and try again; never dropped
    connect(pg, publish, publish, ["failure"])

    call("PUT", f"/flow/process-groups/{pg}/controller-services", {"id": pg, "state": "ENABLED"})
    for _ in range(30):
        services = call("GET", f"/flow/process-groups/{pg}/controller-services")["controllerServices"]
        if all(c["component"]["state"] == "ENABLED" for c in services):
            break
        time.sleep(2)
    else:
        sys.exit("nifi-setup: controller services did not enable: " + "; ".join(
            f"{c['component']['name']}: {c['component'].get('validationErrors')}" for c in services
            if c["component"]["state"] != "ENABLED"))
    call("PUT", f"/flow/process-groups/{pg}", {"id": pg, "state": "RUNNING"})
    time.sleep(5)
    bad = [b["bulletin"]["message"] for b in call("GET", f"/flow/bulletin-board?groupId={pg}")["bulletinBoard"]["bulletins"]
           if b.get("bulletin")]
    print(f"nifi-setup: flow {GROUP!r} running" + (f"; bulletins: {bad}" if bad else ""), flush=True)


if __name__ == "__main__":
    main()
