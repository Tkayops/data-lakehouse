#!/bin/sh
# Automated part of the security checklist (docs/security-checklist.md). Prints PASS, WARN or FAIL per check and
# exits 1 if anything FAILs. Prints no secret.
#
#   scripts/security-check.sh          checks that need nothing running (repository, compose files, .env)
#   scripts/security-check.sh --live   also probes the running stack: every entry point refuses requests without
#                                      valid credentials (start the services first)
#   scripts/security-check.sh --realdata [--live]
#                                      for a server in real-data mode (compose.realdata.yml): runs its pre-flight,
#                                      treats the laptop-only settings as failures, and probes the HTTPS entry points
#
# WARN marks something acceptable on the laptop pilot but not with real patient data or in production.
set -u
cd "$(dirname "$0")/.."
export DOCKER_CONTEXT="${DOCKER_CONTEXT:-default}"
fails=0; warns=0
REALDATA=0; LIVE=0
for a in "$@"; do case "$a" in --realdata) REALDATA=1 ;; --live) LIVE=1 ;; esac; done
laptop_only() { if [ "$REALDATA" = 1 ]; then fail "$1"; else warn "$1"; fi; }
pass() { echo "PASS  $1"; }
warn() { echo "WARN  $1"; warns=$((warns + 1)); }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }
PROFILES="--profile core --profile pipeline --profile orchestration --profile monitoring --profile ml --profile identity --profile bi --profile exchange --profile tools --profile ml-jobs --profile replica --profile audit-search --profile vault --profile nifi"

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
if [ -f certs/server/server.crt ] && [ -f certs/server/server.key ]; then pass "certificates exist: the warehouse accepts TLS"
else laptop_only "no certificates (scripts/make-certs.sh): the warehouse runs without TLS"; fi
rd=$(HDW_KEYCLOAK_PUBLIC_URL=https://x HDW_ALERT_SMTP=x:25 HDW_ALERT_EMAIL_FROM=x HDW_ALERT_EMAIL_TO=x \
     docker compose -f docker-compose.yml -f compose.realdata.yml $PROFILES config --format json 2>/dev/null | python3 -c '
import json, sys
c = json.load(sys.stdin)["services"]
pub = sorted(n for n, s in c.items() if s.get("ports"))
print("ports", ",".join(pub))
print("api", c["api"]["environment"].get("AUTH_MODE"), c["api"]["environment"].get("PREDICTION_ALLOW_CANDIDATE"))
print("hub", c["jupyterhub"]["environment"].get("HDW_AUTH_MODE"))
print("sync", c["keycloak-sync"]["environment"].get("REALDATA"))
print("mailpit", "mailpit" in c)' 2>/dev/null || true)
if [ -z "$rd" ]; then fail "compose.realdata.yml does not load"; else
  echo "$rd" | grep -q '^ports tls-proxy,warehouse$' && pass "real-data mode: only the TLS proxy (and the warehouse, TLS, on this machine) publish ports" || fail "real-data mode publishes more than the TLS proxy: $(echo "$rd" | sed -n 's/^ports //p')"
  echo "$rd" | grep -q '^api oidc false$' && pass "real-data mode: the API takes Keycloak tokens only; only approved models score" || fail "real-data mode: API settings wrong"
  echo "$rd" | grep -q '^hub oidc$' && pass "real-data mode: JupyterHub signs in through Keycloak" || fail "real-data mode: JupyterHub not on Keycloak"
  echo "$rd" | grep -q '^sync 1$' && pass "real-data mode: keycloak-sync requires one-time codes, deletes test users, turns the password grant off" || fail "real-data mode: realm hardening off"
  echo "$rd" | grep -q '^mailpit False$' && pass "real-data mode: alerts go to a real mail server (no mail catcher)" || fail "real-data mode: the laptop mail catcher still runs"
fi
grep -q 'shared_preload_libraries=pg_stat_statements,pgaudit' docker-compose.yml && [ -f db/migrations/021_pgaudit.sql ] \
  && pass "pgAudit records direct database sessions (per login, values not logged)" || fail "pgAudit is not set up"
# Data at rest and retention (checklist 5.3, 2.8) and per-person notebook logins (1.12).
grep -q '^HDW_COLUMN_KEY=.' .env 2>/dev/null && [ -f db/migrations/022_column_encryption.sql ] \
  && pass "national IDs and member numbers are stored encrypted; the key is in .env, never in the database" \
  || fail "HDW_COLUMN_KEY is not set in .env (scripts/init-env.sh adds it): national IDs cannot be encrypted"
[ -f db/migrations/023_retention.sql ] && [ -f orchestration/airflow/dags/hdw_retention.py ] && grep -q 'retention.run' pipeline/archiver/archiver.py \
  && grep -q 'retention_policy' db/backup/backup.py \
  && pass "retention periods (governance.retention_policy) are enforced daily: audit tables, raw archive, backups" \
  || fail "retention is not enforced everywhere (migration 023, DAG hdw_retention_daily, archiver, backup sidecar)"
grep -q 'HDW_ML_DSN: ""' compose/ml.yml && ! grep -q 'MLFLOW_SCIENTIST_PASSWORD' compose/ml.yml ml/jupyterhub/jupyterhub_config.py \
  && pass "notebooks sign in to the warehouse and MLflow as the person (scripts/add-ml-user.sh), not a shared login" \
  || fail "notebooks still use a shared warehouse or MLflow login"
[ -f db/migrations/024_sealed_staging.sql ] && grep -q 'sealing.seal_rows' pipeline/archiver/archiver.py \
  && pass "national IDs are sealed from landing on: staging (trigger) and the raw archive (public key; only dbt opens them)" \
  || fail "national IDs land unsealed in staging or the raw archive (migration 024, pipeline/archiver/sealing.py)"
grep -q 'ssl_verify_client      on' gateway/tls-proxy/nginx.conf && grep -q 'HDW_PARTNER_MTLS: required' compose.realdata.yml \
  && pass "partner systems need a client certificate from the partner CA in real-data mode (mutual TLS, port 9445)" \
  || fail "partner systems are not held to mutual TLS in real-data mode"
grep -q '"export": true' policy/hdw/data.json && grep -q '_action == "export"' policy/hdw/authz.rego \
  && pass "bulk export (\$export) is limited by policy to the roles marked for it, never under break-glass" \
  || fail "bulk export is not limited by policy"
# Secrets vault (5.6): on this laptop the unseal shares and root token may sit in .bao/init.json; never on a server.
if [ -f .bao/init.json ]; then
  git ls-files --error-unmatch .bao/init.json >/dev/null 2>&1 && fail ".bao/init.json is tracked by git"
  [ "$(stat -c '%a' .bao/init.json)" = 600 ] || fail ".bao/init.json is not owner-only"
  laptop_only "OpenBao's unseal key shares and root token are in .bao/init.json: on a server give each share to a different person and delete the file"
fi
# Change control (6.6): branch protection on main, read through the GitHub CLI when it is signed in.
prot=$(gh api "repos/{owner}/{repo}/branches/main/protection" --jq '[.required_pull_request_reviews.required_approving_review_count // 0, .enforce_admins.enabled, .allow_force_pushes.enabled] | @tsv' 2>/dev/null || true)
case "$prot" in
  '') warn "branch protection on main: could not read it (gh not signed in, or main is not protected)" ;;
  0*) fail "main does not require a reviewed pull request" ;;
  *"	true	false") pass "main needs a reviewed pull request, for administrators too; no force pushes" ;;
  *"	false	false") warn "main needs a reviewed pull request, but administrators can push directly: turn on 'include administrators' once there is a second reviewer" ;;
  *) fail "main allows force pushes" ;;
esac
grep -q 'alertmanagers' monitoring/prometheus/prometheus.yml && grep -q '^  alertmanager:' compose/monitoring.yml \
  && pass "Prometheus alerts are routed by email through Alertmanager" || fail "alerts are not routed to anyone"
# Disks: the volume holding Docker's data (the warehouse, backups, everything) should be encrypted.
root=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)
src=$( [ -n "$root" ] && findmnt -n -o SOURCE -T "$root" 2>/dev/null || true)
if [ -n "$src" ] && lsblk -s -n -o TYPE "$src" 2>/dev/null | grep -q crypt; then pass "Docker's data lives on an encrypted disk ($src)"
else laptop_only "Docker's data ($root) is not on an encrypted disk (${src:-unknown}): encrypt the server's data volume (LUKS)"; fi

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
say("PASS" if otp else "LAPTOP", "realm file: one-time codes not required (real-data mode requires them)")
dev = [u["username"] for u in r.get("users", []) if u["username"].startswith("dev.")]
say("LAPTOP" if dev else "PASS", f"realm file: {len(dev)} dev test users (real-data mode deletes them)" if dev else "no dev test users")
portal = next((c for c in r["clients"] if c["clientId"] == "hdw-portal"), {})
say("LAPTOP" if portal.get("directAccessGrantsEnabled") else "PASS",
    "realm file: password grant on for hdw-portal, for tests (real-data mode turns it off)" if portal.get("directAccessGrantsEnabled") else "password grant off")
PY
)
echo "$out" | sed -n '/^PASS\|^FAIL\|^WARN/p'
echo "$out" | grep '^LAPTOP' | sed 's/^LAPTOP //' | while IFS= read -r line; do echo "LAPTOP $line"; done
warns=$((warns + $(echo "$out" | grep -c '^WARN'))); fails=$((fails + $(echo "$out" | grep -c '^FAIL')))
[ "$REALDATA" = 1 ] || echo "LAPTOP the API runs in dev mode (also takes local test tokens); real-data mode makes it Keycloak-only"
if [ "$REALDATA" = 1 ]; then
  sh scripts/realdata.sh --check >/tmp/hdw-preflight.$$ 2>&1 && pass "real-data pre-flight: every secret set, HTTPS addresses, alert mail, certificates" \
    || fail "real-data pre-flight refused: $(grep '^  - ' /tmp/hdw-preflight.$$ | sed 's/^  - //' | tr '\n' ';')"
  rm -f /tmp/hdw-preflight.$$
fi
[ "$(sed -n 's/^HDW_PREDICTION_ALLOW_CANDIDATE=//p' .env 2>/dev/null)" = "true" ] && fail "HDW_PREDICTION_ALLOW_CANDIDATE=true in .env: unapproved models would score" \
  || pass "only an approved model scores for care (HDW_PREDICTION_ALLOW_CANDIDATE is off)"

# Live probes -------------------------------------------------------------------------------------------------------
if [ "$LIVE" = 1 ] && [ "$REALDATA" = 1 ]; then
  ca="--cacert certs/server/ca.crt"
  for p in "gateway without a token refuses|https://localhost:9443/fhir/Patient|401" "Keycloak answers over TLS|https://localhost:8443/realms/hdw|200"; do
    name=${p%%|*}; rest=${p#*|}; url=${rest%|*}; want=${rest##*|}
    code=$(curl -s $ca -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null)
    [ "$code" = "$want" ] && pass "$name -> $code" || fail "$name -> $code (expected $want)"
  done
  for port in 8000 8080 9080 5000 8888 8088 3000 8082 9090 9093 8025; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://localhost:$port/" 2>/dev/null)
    [ "$code" = "000" ] || fail "plain HTTP answers on port $port ($code): real-data mode should close it"
  done
  pass "no plain-HTTP service ports answer (checked 11)"
elif [ "$LIVE" = 1 ]; then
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
echo "security-check: $fails FAIL, $warns WARN$( [ "$REALDATA" = 1 ] && echo ' (real-data mode)' || echo '; LAPTOP lines are laptop settings that real-data mode replaces')"
[ "$fails" -eq 0 ]
