"""Brings a running Keycloak up to date with hdw-realm.json, without resetting it.

Keycloak imports hdw-realm.json only when the realm does not exist yet, so a realm created by an older version of
the file misses what was added since (new scopes, clients, roles, users). This adds what is missing: realm roles,
client scopes and their mappers, clients with their mappers and scope assignments, users with their realm roles,
and the attributes and roles of service-account users. It never changes or deletes anything that exists, and never
touches existing passwords. ${VAR} placeholders are filled from the environment, as Keycloak's own import does.
No secret is printed.

Runs on every `docker compose --profile identity up` (service keycloak-sync), or on demand:
    docker compose --profile identity run --rm keycloak-sync

With REALDATA=1 (real-data mode, compose.realdata.yml) it then hardens the realm for real patient data:
  - every person must set up and use a one-time code (TOTP) at sign-in: new users at their first sign-in, existing
    users at their next one; service accounts (client credentials) are not affected;
  - the dev.* test users are deleted, and the password grant is turned off on every client;
  - the HTTPS addresses of the TLS proxy (HDW_PUBLIC_HOST, default localhost) are added to the clients' redirect URIs.
REALM_NAME points it at another realm, for testing the hardening on a copy.
"""
import json
import os
import re
import sys
import time

import httpx

KC = os.environ.get("KEYCLOAK_URL", "http://keycloak:8080").rstrip("/")
REALM_FILE = os.environ.get("REALM_FILE", "/sync/hdw-realm.json")
added: list[str] = []


def fill(value):
    """Replaces ${VAR} placeholders from the environment, everywhere in the realm document."""
    if isinstance(value, str):
        def sub(m):
            name = m.group(1)
            if name not in os.environ:
                sys.exit(f"keycloak-sync: {name} is not set (it fills a placeholder in {REALM_FILE})")
            return os.environ[name]
        return re.sub(r"\$\{([A-Z0-9_]+)\}", sub, value)
    if isinstance(value, list):
        return [fill(v) for v in value]
    if isinstance(value, dict):
        return {k: fill(v) for k, v in value.items()}
    return value


def admin_client() -> httpx.Client:
    for _ in range(60):  # Keycloak may still be starting
        try:
            r = httpx.post(f"{KC}/realms/master/protocol/openid-connect/token", timeout=10, data={
                "grant_type": "password", "client_id": "admin-cli",
                "username": os.environ.get("KEYCLOAK_ADMIN_USER", "admin"),
                "password": os.environ["KEYCLOAK_ADMIN_PASSWORD"]})
            if r.status_code == 200:
                token = r.json()["access_token"]
                return httpx.Client(base_url=f"{KC}/admin/realms", timeout=30,
                                    headers={"Authorization": f"Bearer {token}"})
            sys.exit(f"keycloak-sync: admin sign-in refused ({r.status_code})")
        except httpx.HTTPError:
            time.sleep(5)
    sys.exit(f"keycloak-sync: Keycloak at {KC} did not answer")


def ok(r: httpx.Response, what: str):
    if r.status_code >= 300:
        sys.exit(f"keycloak-sync: {what} failed ({r.status_code}): {r.text[:300]}")


def strip_ids(obj):
    if isinstance(obj, dict):
        return {k: strip_ids(v) for k, v in obj.items() if k != "id"}
    if isinstance(obj, list):
        return [strip_ids(v) for v in obj]
    return obj


def sync_mappers(kc: httpx.Client, path: str, wanted: list[dict], owner: str):
    have = {m["name"] for m in kc.get(f"{path}/protocol-mappers/models").json()}
    for m in wanted:
        if m["name"] not in have:
            ok(kc.post(f"{path}/protocol-mappers/models", json=strip_ids(m)), f"mapper {m['name']} on {owner}")
            added.append(f"mapper {m['name']} on {owner}")


HTTPS_REDIRECTS = {  # client -> (redirect path, port on the TLS proxy); see compose.realdata.yml
    "superset": ("/oauth-authorized/keycloak", 8444),
    "jupyterhub": ("/hub/oauth_callback", 8889),
    "hdw-portal": ("/*", 9443),
    "mlflow": ("/oauth2/callback", 5443),
    "records-viewer": ("/viewer/*", 9443),
}


def harden(kc: httpx.Client, base: str):
    """Real-data settings. Only ever tightens."""
    actions = {a["alias"]: a for a in kc.get(f"{base}/authentication/required-actions").json()}
    totp = actions.get("CONFIGURE_TOTP")
    if totp and not (totp.get("enabled") and totp.get("defaultAction")):
        ok(kc.put(f"{base}/authentication/required-actions/CONFIGURE_TOTP", json={**totp, "enabled": True, "defaultAction": True}),
           "require one-time codes")
        added.append("one-time code (TOTP) required for every new user")
    users, first = [], 0
    while True:
        page = kc.get(f"{base}/users", params={"first": first, "max": 100, "briefRepresentation": "false"}).json()
        users += page
        if len(page) < 100:
            break
        first += 100
    removed, mfa = [], 0
    for u in users:
        if u["username"].startswith("service-account-"):
            continue
        if u["username"].startswith("dev."):
            ok(kc.delete(f"{base}/users/{u['id']}"), f"delete {u['username']}")
            removed.append(u["username"])
            continue
        has_otp = any(c.get("type") == "otp" for c in kc.get(f"{base}/users/{u['id']}/credentials").json())
        if not has_otp and "CONFIGURE_TOTP" not in (u.get("requiredActions") or []):
            ok(kc.put(f"{base}/users/{u['id']}", json={**u, "requiredActions": [*(u.get("requiredActions") or []), "CONFIGURE_TOTP"]}),
               f"one-time code for {u['username']}")
            mfa += 1
    if removed:
        added.append(f"deleted {len(removed)} test users ({', '.join(sorted(removed))})")
    if mfa:
        added.append(f"{mfa} existing users must set up a one-time code at their next sign-in")
    host = os.environ.get("HDW_PUBLIC_HOST", "localhost")
    for c in kc.get(f"{base}/clients").json():
        change = {}
        if c.get("directAccessGrantsEnabled"):
            change["directAccessGrantsEnabled"] = False
        if c["clientId"] in HTTPS_REDIRECTS:
            path, port = HTTPS_REDIRECTS[c["clientId"]]
            origin = f"https://{host}:{port}"
            uris = list(c.get("redirectUris") or [])
            origins = list(c.get("webOrigins") or [])
            if origin + path not in uris:
                change["redirectUris"] = uris + [origin + path]
            if origin not in origins:
                change["webOrigins"] = origins + [origin]
        if change:
            ok(kc.put(f"{base}/clients/{c['id']}", json={**c, **change}), f"harden client {c['clientId']}")
            added.append(f"client {c['clientId']}: " + ", ".join(
                "password grant off" if k == "directAccessGrantsEnabled" else f"{k} + https://{host}" for k in change))


def remove_client(client_id: str):
    """Offboarding (scripts/remove-exchange-partner.sh): deletes one client; its service account goes with it."""
    realm = os.environ.get("REALM_NAME") or json.load(open(REALM_FILE))["realm"]
    kc = admin_client()
    found = kc.get(f"/{realm}/clients", params={"clientId": client_id}).json()
    if not found:
        print(f"keycloak-sync: no client {client_id} in realm {realm}")
        return
    ok(kc.delete(f"/{realm}/clients/{found[0]['id']}"), f"delete client {client_id}")
    print(f"keycloak-sync: deleted client {client_id} and its service account from realm {realm}")


def main():
    if sys.argv[1:2] == ["--remove-client"]:
        return remove_client(sys.argv[2])
    realm_doc = json.load(open(REALM_FILE))
    realm = os.environ.get("REALM_NAME") or realm_doc["realm"]
    kc = admin_client()
    if kc.get(f"/{realm}").status_code == 404:
        sys.exit(f"keycloak-sync: realm {realm} does not exist yet; Keycloak imports it on its first start")
    base = f"/{realm}"

    # Realm roles.
    have_roles = {r["name"] for r in kc.get(f"{base}/roles").json()}
    for role in realm_doc.get("roles", {}).get("realm", []):
        if role["name"] not in have_roles:
            ok(kc.post(f"{base}/roles", json=strip_ids(role)), f"role {role['name']}")
            added.append(f"role {role['name']}")

    # Client scopes, then their mappers.
    scopes = {s["name"]: s for s in kc.get(f"{base}/client-scopes").json()}
    for scope in realm_doc.get("clientScopes", []):
        if scope["name"] not in scopes:
            ok(kc.post(f"{base}/client-scopes", json=strip_ids(scope)), f"client scope {scope['name']}")
            added.append(f"client scope {scope['name']}")
    scopes = {s["name"]: s for s in kc.get(f"{base}/client-scopes").json()}
    for scope in realm_doc.get("clientScopes", []):
        sync_mappers(kc, f"{base}/client-scopes/{scopes[scope['name']]['id']}", scope.get("protocolMappers", []),
                     f"scope {scope['name']}")

    # Clients: create missing ones; on every client, add missing mappers and scope assignments.
    for client in realm_doc.get("clients", []):
        cid = client["clientId"]
        found = kc.get(f"{base}/clients", params={"clientId": cid}).json()
        if not found:
            ok(kc.post(f"{base}/clients", json=fill(strip_ids(client))), f"client {cid}")
            added.append(f"client {cid}")
            found = kc.get(f"{base}/clients", params={"clientId": cid}).json()
        uuid = found[0]["id"]
        sync_mappers(kc, f"{base}/clients/{uuid}", client.get("protocolMappers", []), f"client {cid}")
        for kind in ("default", "optional"):
            wanted = client.get(f"{kind}ClientScopes") or []
            have = {s["name"] for s in kc.get(f"{base}/clients/{uuid}/{kind}-client-scopes").json()}
            for name in wanted:
                if name not in have and name in scopes:
                    ok(kc.put(f"{base}/clients/{uuid}/{kind}-client-scopes/{scopes[name]['id']}"),
                       f"{kind} scope {name} on {cid}")
                    added.append(f"{kind} scope {name} on client {cid}")

    # Users: create missing ones; give every user its missing realm roles; service accounts get their attributes.
    all_roles = {r["name"]: r for r in kc.get(f"{base}/roles").json()}
    for user in realm_doc.get("users", []):
        if user.get("serviceAccountClientId"):
            client = kc.get(f"{base}/clients", params={"clientId": user["serviceAccountClientId"]}).json()[0]
            current = kc.get(f"{base}/clients/{client['id']}/service-account-user").json()
            attrs = {**(current.get("attributes") or {}), **user.get("attributes", {})}
            if attrs != (current.get("attributes") or {}):
                ok(kc.put(f"{base}/users/{current['id']}", json={**current, "attributes": attrs}),
                   f"attributes of {current['username']}")
                added.append(f"attributes on {current['username']}")
            uid, name = current["id"], current["username"]
        else:
            name = user["username"]
            if os.environ.get("REALDATA") == "1" and name.startswith("dev."):
                continue  # real-data mode: test users are never created, not even for a moment
            found = kc.get(f"{base}/users", params={"username": name, "exact": "true"}).json()
            if not found:
                body = fill(strip_ids({k: v for k, v in user.items() if k not in ("realmRoles", "clientRoles")}))
                ok(kc.post(f"{base}/users", json=body), f"user {name}")
                added.append(f"user {name}")
                found = kc.get(f"{base}/users", params={"username": name, "exact": "true"}).json()
            uid = found[0]["id"]
        have = {r["name"] for r in kc.get(f"{base}/users/{uid}/role-mappings/realm").json()}
        missing = [all_roles[r] for r in user.get("realmRoles", []) if r not in have and r in all_roles]
        if missing:
            ok(kc.post(f"{base}/users/{uid}/role-mappings/realm", json=missing), f"roles of {name}")
            added.append(f"roles {', '.join(r['name'] for r in missing)} for {name}")

    if os.environ.get("REALDATA") == "1":
        harden(kc, base)

    print("keycloak-sync: realm " + realm + (" was already up to date" if not added else ", added:"))
    for item in added:
        print("  " + item)


if __name__ == "__main__":
    main()
