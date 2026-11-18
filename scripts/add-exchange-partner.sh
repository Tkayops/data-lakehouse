#!/bin/sh
# Adds a partner organisation to the FHIR exchange, or makes sure every listed partner has a secret.
#
#   scripts/add-exchange-partner.sh ORG-HIE2 "Northern Health Exchange"
#   scripts/add-exchange-partner.sh --sync-secrets          (init-env.sh runs this)
#
# Adding a partner:
#   - lists it in exchange/partners.json, with its own Keycloak client and its own partition on the exchange server;
#   - adds the client and its service account (role partner, org_id) to identity/keycloak/hdw-realm.json;
#   - writes a random client secret to exchange/partners.env (git-ignored, owner-only), never printing it.
# Then: docker compose --profile identity run --rm keycloak-sync   (creates the client in Keycloak)
#       scripts/partner-cert.sh issue ORG-ID [--csr their.csr]    (its client certificate: mutual TLS, port 9445)
#       docker compose --profile core --profile identity --profile exchange run --rm exchange-load
# The partner receives only patients whose consent permits sharing with its org_id (governance.consent), and reads
# only its own partition through the gateway (gateway/apisix/apisix.yaml).
set -eu
cd "$(dirname "$0")/.."
umask 077
touch exchange/partners.env
python3 - "$@" <<'PY'
import json, re, secrets, sys
args = sys.argv[1:]
partners = json.load(open("exchange/partners.json"))
env_path = "exchange/partners.env"
env = open(env_path).read()

def secret_var(org): return "HDW_EXCHANGE_SECRET_" + re.sub(r"[^A-Z0-9]", "_", org)

def ensure_secret(org):
    global env
    var = secret_var(org)
    if not re.search(rf"^{var}=.", env, re.M):
        env += f"{var}={secrets.token_urlsafe(32)}\n"
        open(env_path, "w").write(env)
        print(f"added a secret for {org} to {env_path} ({var})")

if args[:1] == ["--sync-secrets"]:
    for p in partners: ensure_secret(p["org_id"])
    sys.exit(0)
if len(args) != 2:
    sys.exit('usage: scripts/add-exchange-partner.sh ORG-ID "Name"   or   --sync-secrets')
org, name = args
if not re.fullmatch(r"ORG-[A-Z0-9][A-Z0-9-]{0,30}", org):
    sys.exit("the organisation id must look like ORG-XYZ (capitals, digits, hyphens), as in core.organization")
if any(p["org_id"] == org for p in partners):
    sys.exit(f"{org} is already a partner")
client = "hdw-exchange-" + org[4:].lower()
partner = {"org_id": org, "name": name, "client_id": client, "partition_id": max(p["partition_id"] for p in partners) + 1}
partners.append(partner)
open("exchange/partners.json", "w").write("[\n" + ",\n".join("  " + json.dumps(p) for p in partners) + "\n]\n")

realm_path = "identity/keycloak/hdw-realm.json"
realm = json.load(open(realm_path))
template = next(c for c in realm["clients"] if c["clientId"] == "hdw-exchange-hie1")
realm["clients"].append({**template, "clientId": client, "name": f"FHIR exchange loader for {org}",
                         "description": f"Confidential service client: exchange/load.py reads the Data API as the partner {org} ({name}).",
                         "secret": "${" + secret_var(org) + "}"})
realm["users"].append({"username": f"service-account-{client}", "enabled": True, "serviceAccountClientId": client,
                       "attributes": {"org_id": [org], "clearance": ["N"]}, "realmRoles": ["partner"]})
json.dump(realm, open(realm_path, "w"), indent=2, ensure_ascii=False); open(realm_path, "a").write("\n")
ensure_secret(org)
print(f"added {org} ({name}): client {client}, partition {partner['partition_id']}")
print("next: docker compose --profile identity run --rm keycloak-sync, then run exchange-load;\n"
      f"      scripts/partner-cert.sh issue {org} [--csr their.csr] for its client certificate (real-data mode requires it)")
PY
