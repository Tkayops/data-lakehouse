"""Exchange loader (phase 3): copies what each partner may see from the Data API into the HAPI FHIR exchange server.

For every partner in partners.json, it reads the Data API as that partner organisation with purpose TREAT, so the
policy engine, the patients' consent, sensitivity labels and row-level security decide what is copied, and every page
it reads is in the audit log. Each partner has its own partition on the exchange server, named by its org_id
(/fhir/<ORG-ID>/...), and the gateway lets a partner read only its own (gateway/apisix/apisix.yaml). Each page goes
in as one transaction of PUTs, so a rerun updates in place. Afterwards anything in a partner's partition that the
partner can no longer see (a consent withdrawn, a label added) is deleted, and the partition is purged ($expunge) of
deleted records and earlier versions, so what a partner may no longer see does not stay in the server's history.

Each partner signs in as its own Keycloak service client (client credentials; the service account carries the partner
role and org_id), with the secret HDW_EXCHANGE_SECRET_<ORG_ID> from exchange/partners.env. Without it, and only with
EXCHANGE_AUTH=dev, the loader falls back to a local test token signed with DEV_JWT_SECRET.

    docker compose --profile core --profile identity --profile exchange run --rm exchange-load
    EXCHANGE_PARTNERS=ORG-HIE1 ...   (only these partners)
    python /exchange/load.py --remove ORG-ID     (offboarding: empties and deletes that partner's partition)
Add a partner with scripts/add-exchange-partner.sh; remove one with scripts/remove-exchange-partner.sh.
"""
import json
import os
import pathlib
import re
import sys
import time
from urllib.parse import urlsplit

import httpx
import jwt

API = os.environ.get("API_URL", "http://api:8000")
HAPI = os.environ.get("EXCHANGE_URL", "http://fhir-exchange:8080/fhir").rstrip("/")
TOKEN_URL = os.environ.get("EXCHANGE_TOKEN_URL", "http://keycloak:8080/realms/hdw/protocol/openid-connect/token")
PARTNERS = json.loads((pathlib.Path(__file__).parent / "partners.json").read_text())
# Clinical record types a partner receives for care. Claims, finance and operations are not exchanged.
TYPES = ["Patient", "Encounter", "Condition", "Observation", "Procedure", "ServiceRequest", "DiagnosticReport",
         "Medication", "MedicationRequest", "MedicationDispense"]
FHIR_JSON = {"Content-Type": "application/fhir+json"}


def secret_var(org: str) -> str:
    return "HDW_EXCHANGE_SECRET_" + re.sub(r"[^A-Z0-9]", "_", org)


class PartnerAuth(httpx.Auth):
    """Bearer token for every Data API call as one partner, renewed a minute before it expires."""

    def __init__(self, partner: dict):
        self.partner, self.token, self.expires = partner, None, 0.0

    def auth_flow(self, request):
        if time.monotonic() > self.expires - 60:
            self.token, self.expires = self._new_token()
        request.headers["Authorization"] = f"Bearer {self.token}"
        yield request

    def _new_token(self) -> tuple[str, float]:
        org, client = self.partner["org_id"], self.partner["client_id"]
        secret = os.environ.get(secret_var(org))
        if secret:
            r = httpx.post(TOKEN_URL, data={"grant_type": "client_credentials", "client_id": client,
                                            "client_secret": secret}, timeout=30)
            if r.status_code != 200:
                sys.exit(f"Keycloak refused the {client} client credentials ({r.status_code}); is the identity profile up "
                         "and the realm synced (docker compose --profile identity run --rm keycloak-sync)?")
            body = r.json()
            return body["access_token"], time.monotonic() + int(body.get("expires_in", 300))
        if os.environ.get("EXCHANGE_AUTH") != "dev" or not os.environ.get("DEV_JWT_SECRET"):
            sys.exit(f"{secret_var(org)} is not set (exchange/partners.env; scripts/add-exchange-partner.sh --sync-secrets), "
                     "or set EXCHANGE_AUTH=dev with DEV_JWT_SECRET for a local test token")
        now = int(time.time())
        claims = {"iss": "hdw-dev", "aud": "hdw-api", "sub": f"exchange-loader-{org}", "iat": now, "exp": now + 3600,
                  "realm_access": {"roles": ["partner"]}, "scope": "user/*.rs", "org_id": org,
                  "facility_ids": [], "clearance": "N", "sensitivity": []}
        return jwt.encode(claims, os.environ["DEV_JWT_SECRET"], algorithm="HS256"), time.monotonic() + 3600


def wait_for_hapi(client: httpx.Client, seconds: int = 300):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if client.get(f"{HAPI}/DEFAULT/metadata", timeout=10).status_code == 200:
                return
        except httpx.HTTPError:
            pass
        time.sleep(5)
    sys.exit(f"exchange server at {HAPI} did not answer within {seconds} seconds")


def ensure_partition(hapi: httpx.Client, partner: dict):
    """Creates the partner's partition the first time (partition id and name from partners.json)."""
    pid, org = partner["partition_id"], partner["org_id"]
    read = hapi.get(f"{HAPI}/DEFAULT/$partition-management-read-partition", params={"id": pid})
    if read.status_code == 200:
        name = next((p.get("valueCode") for p in read.json().get("parameter", []) if p["name"] == "name"), None)
        if name != org:
            sys.exit(f"partition {pid} on the exchange server is named {name!r}, not {org}: fix exchange/partners.json")
        return
    params = {"resourceType": "Parameters", "parameter": [
        {"name": "id", "valueInteger": pid}, {"name": "name", "valueCode": org},
        {"name": "description", "valueString": partner.get("name", org)}]}
    hapi.post(f"{HAPI}/DEFAULT/$partition-management-create-partition", json=params, headers=FHIR_JSON).raise_for_status()
    print(f"  created partition {pid} for {org}")


def page_url(base: str, link: str) -> str:
    """HAPI writes paging links with its public address (the gateway); follow them on the internal one."""
    return f"{base}?{urlsplit(link).query}"


def load_type(api: httpx.Client, hapi: httpx.Client, base: str, rtype: str) -> set[str]:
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
            w = hapi.post(base, json=tx, headers=FHIR_JSON)
            if w.status_code >= 300:
                sys.exit(f"{rtype}: exchange server refused a page ({w.status_code}): {w.text[:500]}")
            loaded.update(res["id"] for res in resources)
        url = next((link["url"] for link in bundle.get("link", []) if link["relation"] == "next"), None)
    return loaded


def remove_stale(hapi: httpx.Client, base: str, rtype: str, keep: set[str]) -> int:
    held: set[str] = set()
    url = f"{base}/{rtype}?_elements=id&_count=200"
    while url:
        bundle = hapi.get(url).raise_for_status().json()
        held.update(e["resource"]["id"] for e in bundle.get("entry") or [])
        nxt = next((link["url"] for link in bundle.get("link", []) if link["relation"] == "next"), None)
        url = page_url(base, nxt) if nxt else None
    stale = sorted(held - keep)
    for i in range(0, len(stale), 100):
        tx = {"resourceType": "Bundle", "type": "transaction",
              "entry": [{"request": {"method": "DELETE", "url": f"{rtype}/{rid}"}} for rid in stale[i:i + 100]]}
        hapi.post(base, json=tx, headers=FHIR_JSON).raise_for_status()
    return len(stale)


def expunge(hapi: httpx.Client, base: str):
    """Purges deleted records and earlier versions from one partition."""
    params = {"resourceType": "Parameters", "parameter": [
        {"name": "expungeDeletedResources", "valueBoolean": True}, {"name": "expungePreviousVersions", "valueBoolean": True}]}
    hapi.post(f"{base}/$expunge", json=params, headers=FHIR_JSON).raise_for_status()


def remove_partner(hapi: httpx.Client, partner: dict):
    """Offboarding: deletes everything in the partner's partition, purges it, then deletes the partition."""
    org, pid = partner["org_id"], partner["partition_id"]
    base = f"{HAPI}/{org}"
    for rtype in reversed(TYPES):
        r = hapi.delete(f"{base}/{rtype}", params={"_lastUpdated": "gt1900-01-01"})
        if r.status_code >= 300 and r.status_code != 404:
            sys.exit(f"could not empty {rtype} in {org}'s partition ({r.status_code}): {r.text[:300]}")
    expunge(hapi, base)
    params = {"resourceType": "Parameters", "parameter": [{"name": "id", "valueInteger": pid}]}
    hapi.post(f"{HAPI}/DEFAULT/$partition-management-delete-partition", json=params, headers=FHIR_JSON).raise_for_status()
    print(f"exchange-load: {org}'s partition {pid} emptied, purged and deleted")


def load_partner(hapi: httpx.Client, partner: dict) -> int:
    org = partner["org_id"]
    base = f"{HAPI}/{org}"
    ensure_partition(hapi, partner)
    signed_in = partner["client_id"] if os.environ.get(secret_var(org)) else "a local test token"
    print(f"exchange-load: {org} ({partner.get('name', '')}) into partition {partner['partition_id']}, signed in as {signed_in}")
    headers = {"X-Purpose-Of-Use": "TREAT", "X-Request-Id": f"exchange-load-{org}-{int(time.time())}"}
    with httpx.Client(headers=headers, auth=PartnerAuth(partner), timeout=120) as api:
        loaded = {rtype: load_type(api, hapi, base, rtype) for rtype in TYPES}
    for rtype in reversed(TYPES):
        removed = remove_stale(hapi, base, rtype, loaded[rtype])
        print(f"  {rtype:20} {len(loaded[rtype]):6} held   {removed:5} removed")
    expunge(hapi, base)
    return sum(len(v) for v in loaded.values())


def main():
    if sys.argv[1:2] == ["--remove"]:
        org = sys.argv[2]
        partner = next((p for p in PARTNERS if p["org_id"] == org), None)
        if partner is None:
            sys.exit(f"{org} is not in partners.json")
        with httpx.Client(timeout=300) as hapi:
            wait_for_hapi(hapi)
            remove_partner(hapi, partner)
        return
    only = {o for o in os.environ.get("EXCHANGE_PARTNERS", "").split(",") if o}
    partners = [p for p in PARTNERS if not only or p["org_id"] in only]
    with httpx.Client(timeout=300) as hapi:
        wait_for_hapi(hapi)
        totals = {p["org_id"]: load_partner(hapi, p) for p in partners}
    print("exchange-load: done, " + ", ".join(f"{org} {n} resources" for org, n in totals.items()))


if __name__ == "__main__":
    main()
