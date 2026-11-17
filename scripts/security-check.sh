#!/bin/sh
# Automated part of the security checklist (docs/security-checklist.md). Prints PASS, WARN or FAIL per check and
# exits 1 if anything FAILs. Prints no secret.
#
#   scripts/security-check.sh          checks that need nothing running (repository, compose files, .env)
#   scripts/security-check.sh --live   also probes the running stack: every entry point refuses requests without
#                                      valid credentials (start the services first)
#
# WARN marks something acceptable on the laptop pilot but not with real patient data or in production.
set -u
cd "$(dirname "$0")/.."
export DOCKER_CONTEXT="${DOCKER_CONTEXT:-default}"
fails=0; warns=0
pass() { echo "PASS  $1"; }
warn() { echo "WARN  $1"; warns=$((warns + 1)); }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }
PROFILES="--profile core --profile pipeline --profile orchestration --profile monitoring --profile ml --profile identity --profile bi --profile exchange --profile tools --profile ml-jobs"

# Secrets -----------------------------------------------------------------------------------------------------
for f in .env identity/keycloak/dev-users.env; do
  if git ls-files --error-unmatch "$f" >/dev/null 2>&1; then fail "$f is tracked by git"; else pass "$f is not tracked by git"; fi
  if [ -f "$f" ]; then
    mode=$(stat -c '%a' "$f")
    case "$mode" in 600|400) pass "$f is readable by its owner only ($mode)" ;; *) fail "$f has mode $mode; run: chmod 600 $f" ;; esac
  fi
done
if git grep -I -l -E -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' >/dev/null 2>&1; then fail "a private key is committed"; else pass "no private key is committed"; fi
# Literal passwords in compose files: every password and secret must come from .env (${...}), dev defaults aside.
literal=$(grep -n -E '^\s*[A-Z_]*(PASSWORD|SECRET)[A-Z_]*:\s+[^$[:space:]]' docker-compose.yml compose/*.yml | grep -v -E '_FILE:|_PATH:' || true)
if [ -n "$literal" ]; then fail "literal password or secret in a compose file: $(echo "$literal" | cut -d: -f1,2 | tr '\n' ' ')"; else pass "compose files take every password and secret from .env"; fi
dev_defaults=$(grep -c -E -- '-dev-only\}' docker-compose.yml compose/*.yml | awk -F: '{s+=$2} END {print s}')
warn "$dev_defaults compose settings fall back to a '-dev-only' value when .env lacks them: set every one in production"

# Network -------------------------------------------------------------------------------------------------------
ports=$(docker compose $PROFILES config --format json 2>/dev/null | python3 -c '
import json, sys
for name, s in json.load(sys.stdin)["services"].items():
    for p in s.get("ports") or []:
        print(name, p.get("host_ip") or "0.0.0.0", p.get("published"))')
if [ -z "$ports" ]; then fail "could not read the compose configuration"; else
  open_ports=$(echo "$ports" | awk '$2 != "127.0.0.1" && $2 != "::1"')
  if [ -n "$open_ports" ]; then fail "ports open beyond this machine: $(echo "$open_ports" | tr '\n' ';')"
  else pass "all $(echo "$ports" | wc -l) published ports bind to 127.0.0.1"; fi
  if echo "$ports" | grep -q '^fhir-exchange '; then fail "the exchange server publishes a port (it has no sign-in)"; else pass "the exchange server publishes no port"; fi
fi
if grep -q -E '^\s*ssl:|ssl_trusted_certificate|"https"' gateway/apisix/config.yaml 2>/dev/null; then pass "the gateway has TLS settings"
else warn "no TLS: the gateway and services speak plain HTTP (localhost only in the pilot)"; fi

# Supply chain ----------------------------------------------------------------------------------------------------
images=$(docker compose $PROFILES config --format json 2>/dev/null | python3 -c '
import json, sys
for name, s in json.load(sys.stdin)["services"].items():
    if s.get("image"): print(name, s["image"])')
unpinned=$(echo "$images" | awk '{n=split($2, a, ":"); if (n < 2 || a[n] == "latest") print $1}')
if [ -n "$unpinned" ]; then fail "images without a pinned version: $(echo "$unpinned" | tr '\n' ' ')"; else pass "every image names a pinned version"; fi
loose=$(grep -h -v -E '^\s*(#|$|-r )' api/requirements.txt ml/workbench/requirements.txt ml/monitoring/requirements.txt pipeline/archiver/requirements.txt 2>/dev/null | grep -v '==' || true)
if [ -n "$loose" ]; then fail "Python packages without an exact version: $(echo "$loose" | tr '\n' ' ')"; else pass "Python packages are pinned to exact versions"; fi
rootful=""
for d in api pipeline/archiver pipeline/fhir-validation ml/mlflow bi/superset orchestration/airflow; do
  last=$(grep -E '^USER ' "$d/Dockerfile" 2>/dev/null | tail -1 | awk '{print $2}')
  [ -z "$last" ] || [ "$last" = "root" ] && rootful="$rootful $d"
done
if [ -n "$rootful" ]; then fail "images built here that run as root:$rootful"; else pass "images built here run as a non-root user"; fi

# Identity and access -----------------------------------------------------------------------------------------------
realm=identity/keycloak/hdw-realm.json
out=$(python3 - "$realm" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
def say(level, msg): print(f"{level:5} {msg}")
say("PASS" if r.get("bruteForceProtected") else "FAIL", "Keycloak brute-force protection is " + ("on" if r.get("bruteForceProtected") else "off"))
policy = r.get("passwordPolicy") or ""
say("PASS" if "length(" in policy else "FAIL", f"Keycloak password policy: {policy or 'none'}")
say("PASS" if int(r.get("accessTokenLifespan", 9999)) <= 900 else "WARN", f"access tokens last {r.get('accessTokenLifespan')} s")
say("PASS" if r.get("eventsEnabled") and r.get("adminEventsEnabled") else "FAIL", "Keycloak sign-in and admin events are recorded")
otp = any(a.get("alias") == "CONFIGURE_TOTP" and a.get("defaultAction") for a in r.get("requiredActions", []))
say("PASS" if otp else "WARN", "second factor (one-time code) is " + ("required for new users" if otp else "not required: enable before real patient data"))
dev = [u["username"] for u in r.get("users", []) if u["username"].startswith("dev.")]
say("WARN" if dev else "PASS", f"{len(dev)} dev test users in the realm file: remove them outside the laptop" if dev else "no dev test users")
portal = next((c for c in r["clients"] if c["clientId"] == "hdw-portal"), {})
say("WARN" if portal.get("directAccessGrantsEnabled") else "PASS",
    "password grant is " + ("on for hdw-portal (testing): turn off in production" if portal.get("directAccessGrantsEnabled") else "off"))
PY
)
echo "$out"
warns=$((warns + $(echo "$out" | grep -c '^WARN'))); fails=$((fails + $(echo "$out" | grep -c '^FAIL')))
[ "$(sed -n 's/^HDW_AUTH_MODE=//p' .env 2>/dev/null)" = "oidc" ] && pass "the API accepts Keycloak tokens only (HDW_AUTH_MODE=oidc)" \
  || warn "the API is in dev mode: it accepts local test tokens; set HDW_AUTH_MODE=oidc with real data"
[ "$(sed -n 's/^HDW_PREDICTION_ALLOW_CANDIDATE=//p' .env 2>/dev/null)" = "true" ] && fail "HDW_PREDICTION_ALLOW_CANDIDATE=true in .env: unapproved models would score" \
  || pass "only an approved model scores for care (HDW_PREDICTION_ALLOW_CANDIDATE is off)"

# Live probes -------------------------------------------------------------------------------------------------------
if [ "${1:-}" = "--live" ]; then
  probe() {  # name, url, expected code(s)
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$2" 2>/dev/null)
    case " $3 " in *" $code "*) pass "$1 -> $code" ;; *) [ "$code" = "000" ] && warn "$1: not running" || fail "$1 -> $code (expected $3)" ;; esac
  }
  probe "Data API without a token refuses" http://localhost:8000/fhir/Patient 401
  probe "gateway without a token refuses" http://localhost:9080/fhir/Patient 401
  probe "gateway exchange route without a token refuses" http://localhost:9080/exchange/fhir/Patient 401
  probe "MLflow without sign-in refuses" http://localhost:5000/api/2.0/mlflow/registered-models/search 401
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Authorization: Bearer x.y.z" http://localhost:8000/fhir/Patient 2>/dev/null)
  [ "$code" = "401" ] && pass "Data API refuses a malformed token -> 401" || { [ "$code" = "000" ] || fail "Data API with a malformed token -> $code"; }
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://localhost:8090/fhir/metadata 2>/dev/null)
  [ "$code" = "000" ] && pass "nothing answers on the old exchange port 8090" || fail "something answers on port 8090 ($code)"
fi

echo "---"
echo "security-check: $fails FAIL, $warns WARN (WARN: fine on the laptop pilot, not with real data; see docs/security-checklist.md)"
[ "$fails" -eq 0 ]
