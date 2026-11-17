"""Exchange loader (phase 3): copies what a partner may see from the Data API into the HAPI FHIR exchange server.

It reads the Data API as the partner organisation with purpose TREAT, so the policy engine, the patients' consent,
sensitivity labels and row-level security decide what is copied, and every page it reads is in the audit log.
Each page goes to HAPI as one transaction of PUTs, so a rerun updates in place. Afterwards anything in HAPI that the
partner can no longer see (a consent withdrawn, a label added) is deleted.

It signs in as the partner's own Keycloak service client (hdw-exchange-hie1: client credentials; its service account
carries the partner role and org_id), with EXCHANGE_CLIENT_SECRET. Without that secret, and only with
EXCHANGE_AUTH=dev, it falls back to a local test token signed with DEV_JWT_SECRET.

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
TOKEN_URL = os.environ.get("EXCHANGE_TOKEN_URL", "http://keycloak:8080/realms/hdw/protocol/openid-connect/token")
CLIENT_ID = os.environ.get("EXCHANGE_CLIENT_ID", "hdw-exchange-hie1")
# Clinical record types a partner receives for care. Claims, finance and operations are not exchanged.
TYPES = ["Patient", "Encounter", "Condition", "Observation", "Procedure", "ServiceRequest", "DiagnosticReport",
         "Medication", "MedicationRequest", "MedicationDispense"]


class PartnerAuth(httpx.Auth):
    """Bearer token for every Data API call, renewed a minute before it expires."""

    def __init__(self):
        self.token, self.expires = None, 0.0

    def auth_flow(self, request):
        if time.monotonic() > self.expires - 60:
            self.token, self.expires = self._new_token()
        request.headers["Authorization"] = f"Bearer {self.token}"
        yield request

    def _new_token(self) -> tuple[str, float]:
        secret = os.environ.get("EXCHANGE_CLIENT_SECRET")
        if secret:
            r = httpx.post(TOKEN_URL, data={"grant_type": "client_credentials", "client_id": CLIENT_ID,
                                            "client_secret": secret}, timeout=30)
            if r.status_code != 200:
                sys.exit(f"Keycloak refused the {CLIENT_ID} client credentials ({r.status_code}); is the identity profile up "
                         "and the realm synced (docker compose --profile identity run --rm keycloak-sync)?")
            body = r.json()
            return body["access_token"], time.monotonic() + int(body.get("expires_in", 300))
        if os.environ.get("EXCHANGE_AUTH") != "dev" or not os.environ.get("DEV_JWT_SECRET"):
            sys.exit("EXCHANGE_CLIENT_SECRET is not set (or set EXCHANGE_AUTH=dev with DEV_JWT_SECRET for a local test token)")
        now = int(time.time())
        claims = {"iss": "hdw-dev", "aud": "hdw-api", "sub": "exchange-loader", "iat": now, "exp": now + 3600,
                  "realm_access": {"roles": ["partner"]}, "scope": "user/*.rs", "org_id": ORG,
                  "facility_ids": [], "clearance": "N", "sensitivity": []}
        return jwt.encode(claims, os.environ["DEV_JWT_SECRET"], algorithm="HS256"), time.monotonic() + 3600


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
    headers = {"X-Purpose-Of-Use": "TREAT", "X-Request-Id": f"exchange-load-{int(time.time())}"}
    with httpx.Client(headers=headers, auth=PartnerAuth(), timeout=120) as api, httpx.Client(timeout=300) as hapi:
        wait_for_hapi(hapi)
        print(f"exchange-load: copying what {ORG} may see into {HAPI}, signed in as "
              f"{CLIENT_ID if os.environ.get('EXCHANGE_CLIENT_SECRET') else 'a local test token'}")
        loaded = {}
        for rtype in TYPES:
            loaded[rtype] = load_type(api, hapi, rtype)
        for rtype in reversed(TYPES):
            removed = remove_stale(hapi, rtype, loaded[rtype])
            print(f"  {rtype:20} {len(loaded[rtype]):6} held   {removed:5} removed")
        print(f"exchange-load: done, {sum(len(v) for v in loaded.values())} resources")


if __name__ == "__main__":
    main()
