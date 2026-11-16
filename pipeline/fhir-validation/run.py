"""Exports a sample of every FHIR resource type the API serves, in identified and de-identified form, validates them
with the HL7 FHIR validator against base R4, prints a summary and records it in audit.dq_result.
Exit code 1 if any resource has an error. Uses the API's own mappers (mounted at /srv/app), so it tests what the API returns.
"""
import collections
import json
import os
import pathlib
import subprocess
import sys

import psycopg2
import psycopg2.extras

from app import fhir

OUT = pathlib.Path("/tmp/fhir-samples")
PER_TYPE = int(os.environ.get("SAMPLES_PER_TYPE", "25"))
DEID = {"name", "national_id", "phone", "email", "address", "birth_date", "free_text", "patient_id"}


def export(conn) -> int:
    OUT.mkdir(parents=True, exist_ok=True)
    n = 0
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        for name, t in fhir.FHIR_TYPES.items():
            join = "" if name == "Patient" else ", p.research_id"
            src = t.sql({})
            sql = (f"SELECT t.* FROM {src} t" if name == "Patient"
                   else f"SELECT t.*{join} FROM {src} t LEFT JOIN core.patient p ON p.patient_id = t.patient_id")
            cur.execute(sql + " ORDER BY random() LIMIT %s", (PER_TYPE,))
            for i, row in enumerate(cur.fetchall()):
                for variant, mask in (("full", set()), ("deid", DEID)):
                    res = fhir.map_patient(row, mask) if name == "Patient" else t.mapper(row, mask)
                    (OUT / f"{name}-{variant}-{i}.json").write_text(json.dumps(res, default=str))
                    n += 1
    return n


def validate() -> list[dict]:
    results = OUT / "results.json"
    subprocess.run(["java", "-Xmx768m", "-jar", "/opt/validator_cli.jar", str(OUT), "-version", "4.0.1", "-tx", "n/a",
                    "-extension", "any", "-output", str(results)], capture_output=True, text=True)
    doc = json.loads(results.read_text())
    outcomes = [e["resource"] for e in doc.get("entry", [])] if doc.get("resourceType") == "Bundle" else [doc]
    issues = []
    for oo in outcomes:
        file = next((x.get("valueString") for x in oo.get("extension", []) if x.get("url", "").endswith("operationoutcome-file")), "?")
        for i in oo.get("issue", []):
            issues.append({"file": pathlib.Path(file).name, "severity": i.get("severity"),
                           "where": ",".join(i.get("expression", []) or i.get("location", [])),
                           "message": (i.get("details") or {}).get("text") or i.get("diagnostics", "")})
    return issues


def main():
    conn = psycopg2.connect(os.environ["EXPORT_DSN"])
    n = export(conn)
    issues = validate()
    errors = [i for i in issues if i["severity"] in ("error", "fatal")]
    warnings = [i for i in issues if i["severity"] == "warning"]
    by_type = collections.Counter(i["file"].split("-")[0] for i in errors)
    print(f"FHIR validation: {n} resources, {len(errors)} errors, {len(warnings)} warnings")
    for e in errors[:15]:
        print(f"  ERROR {e['file']}: {e['where']}: {e['message'][:160]}")
    common = collections.Counter(w["message"][:110] for w in warnings).most_common(5)
    for msg, c in common:
        print(f"  warning x{c}: {msg}")
    status = "pass" if not errors else "fail"
    with conn, conn.cursor() as cur:
        cur.execute("INSERT INTO audit.dq_result (check_name, status, details) VALUES (%s, %s, %s)",
                    ("fhir_validation_r4", status, json.dumps({"resources": n, "errors": len(errors), "warnings": len(warnings),
                                                               "errors_by_type": by_type, "validator": "HAPI 7.0.2"})))
    sys.exit(0 if not errors else 1)


if __name__ == "__main__":
    main()
