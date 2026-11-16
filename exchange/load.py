"""Exchange loader (phase 3): copies what a partner may see from the Data API into the HAPI FHIR exchange server.

It reads the Data API as the partner organisation with purpose TREAT, so the policy engine, the patients' consent,
sensitivity labels and row-level security decide what is copied, and every page it reads is in the audit log.
Each page goes to HAPI as one transaction of PUTs, so a rerun updates in place. Afterwards anything in HAPI that the
partner can no longer see (a consent withdrawn, a label added) is deleted.

Dev mode: the partner token is a local test token signed with DEV_JWT_SECRET. In production the loader would use the
partner's Keycloak client credentials instead.

    docker compose --profile core --profile exchange run --rm exchange-load
"""
import os
import sys
import time
from urllib.parse import urlsplit

import httpx
import jwt

API = os.environ.get("API_URL", "http://api:8000")
HAPI = os.environ.get("EXCHANGE_URL", "http://fhir-exchange:8080/fhir").rstrip("/")
ORG = os.environ.get("EXCHANGE_PARTNER_ORG", "ORG-HIE1")
# Clinical record types a partner receives for care. Claims, finance and operations are not exchanged.
TYPES = ["Patient", "Encounter", "Condition", "Observation", "Procedure", "ServiceRequest", "DiagnosticReport",
         "Medication", "MedicationRequest", "MedicationDispense"]


def partner_token() -> str:
    now = int(time.time())
    claims = {"iss": "hdw-dev", "aud": "hdw-api", "sub": "exchange-loader", "iat": now, "exp": now + 3600,
              "realm_access": {"roles": ["partner"]}, "scope": "user/*.rs", "org_id": ORG,
              "facility_ids": [], "clearance": "N", "sensitivity": []}
    return jwt.encode(claims, os.environ["DEV_JWT_SECRET"], algorithm="HS256")


def wait_for_hapi(client: httpx.Client, seconds: int = 300):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if client.get(f"{HAPI}/metadata", timeout=10).status_code == 200:
                return
        except httpx.HTTPError:
            pass
        time.sleep(5)
    sys.exit(f"exchange server at {HAPI} did not answer within {seconds} seconds")


def hapi_page_url(link: str) -> str:
    """HAPI writes paging links with its public address (the gateway); follow them on the internal one."""
    return f"{HAPI}?{urlsplit(link).query}"


def load_type(api: httpx.Client, hapi: httpx.Client, rtype: str) -> set[str]:
    loaded: set[str] = set()
    url = f"{API}/fhir/{rtype}?_count=100"
    while url:
        r = api.get(url)
        if r.status_code == 403:
            print(f"  {rtype}: not allowed for the partner, skipped")
            return loaded
        r.raise_for_status()
        bundle = r.json()
        resources = [e["resource"] for e in bundle.get("entry") or []]
        if resources:
            tx = {"resourceType": "Bundle", "type": "transaction",
                  "entry": [{"resource": res, "request": {"method": "PUT", "url": f"{rtype}/{res['id']}"}}
                            for res in resources]}
            w = hapi.post(HAPI, json=tx, headers={"Content-Type": "application/fhir+json"})
            if w.status_code >= 300:
                sys.exit(f"{rtype}: exchange server refused a page ({w.status_code}): {w.text[:500]}")
            loaded.update(res["id"] for res in resources)
        url = next((link["url"] for link in bundle.get("link", []) if link["relation"] == "next"), None)
    return loaded


def remove_stale(hapi: httpx.Client, rtype: str, keep: set[str]) -> int:
    held: set[str] = set()
    url = f"{HAPI}/{rtype}?_elements=id&_count=200"
    while url:
        bundle = hapi.get(url).raise_for_status().json()
        held.update(e["resource"]["id"] for e in bundle.get("entry") or [])
        nxt = next((link["url"] for link in bundle.get("link", []) if link["relation"] == "next"), None)
        url = hapi_page_url(nxt) if nxt else None
    stale = sorted(held - keep)
    for i in range(0, len(stale), 100):
        tx = {"resourceType": "Bundle", "type": "transaction",
              "entry": [{"request": {"method": "DELETE", "url": f"{rtype}/{rid}"}} for rid in stale[i:i + 100]]}
        hapi.post(HAPI, json=tx, headers={"Content-Type": "application/fhir+json"}).raise_for_status()
    return len(stale)


def main():
    headers = {"Authorization": f"Bearer {partner_token()}", "X-Purpose-Of-Use": "TREAT",
               "X-Request-Id": f"exchange-load-{int(time.time())}"}
    with httpx.Client(headers=headers, timeout=120) as api, httpx.Client(timeout=300) as hapi:
        wait_for_hapi(hapi)
        print(f"exchange-load: copying what {ORG} may see into {HAPI}")
        loaded = {}
        for rtype in TYPES:
            loaded[rtype] = load_type(api, hapi, rtype)
        for rtype in reversed(TYPES):
            removed = remove_stale(hapi, rtype, loaded[rtype])
            print(f"  {rtype:20} {len(loaded[rtype]):6} held   {removed:5} removed")
        print(f"exchange-load: done, {sum(len(v) for v in loaded.values())} resources")


if __name__ == "__main__":
    main()
