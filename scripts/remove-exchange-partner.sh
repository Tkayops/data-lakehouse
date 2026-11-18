#!/bin/sh
# Offboards a partner organisation from the FHIR exchange:
#   1. empties its partition on the exchange server, purges it ($expunge) and deletes the partition;
#   2. deletes its Keycloak client and service account, so no new token can be issued, and revokes its client
#      certificate (scripts/partner-cert.sh), so the TLS proxy refuses its connections;
#   3. removes it from exchange/partners.json, identity/keycloak/hdw-realm.json and exchange/partners.env.
# Needs the identity and exchange profiles running. The patients' consent records are not touched.
#
#   scripts/remove-exchange-partner.sh ORG-HIE2
set -eu
cd "$(dirname "$0")/.."
org=${1:?usage: scripts/remove-exchange-partner.sh ORG-ID}
client=$(python3 -c "import json,sys; p=[x for x in json.load(open('exchange/partners.json')) if x['org_id']==sys.argv[1]]; print(p[0]['client_id'] if p else '')" "$org")
[ -n "$client" ] || { echo "$org is not in exchange/partners.json"; exit 1; }
docker compose --profile core --profile identity --profile exchange run --rm exchange-load python /exchange/load.py --remove "$org"
docker compose --profile identity run --rm keycloak-sync python /sync/sync_realm.py --remove-client "$client"
[ -f certs/partner-ca/index.txt ] && scripts/partner-cert.sh revoke "$org"
python3 - "$org" "$client" <<'PY'
import json, re, sys
org, client = sys.argv[1:]
partners = [p for p in json.load(open("exchange/partners.json")) if p["org_id"] != org]
open("exchange/partners.json", "w").write("[\n" + ",\n".join("  " + json.dumps(p) for p in partners) + "\n]\n")
realm_path = "identity/keycloak/hdw-realm.json"
realm = json.load(open(realm_path))
realm["clients"] = [c for c in realm["clients"] if c["clientId"] != client]
realm["users"] = [u for u in realm["users"] if u.get("serviceAccountClientId") != client]
json.dump(realm, open(realm_path, "w"), indent=2, ensure_ascii=False); open(realm_path, "a").write("\n")
var = "HDW_EXCHANGE_SECRET_" + re.sub(r"[^A-Z0-9]", "_", org)
env = "exchange/partners.env"
lines = [l for l in open(env).read().splitlines(keepends=True) if not l.startswith(var + "=")]
open(env, "w").write("".join(lines))
print(f"removed {org} from exchange/partners.json, the realm file and {env}")
PY
