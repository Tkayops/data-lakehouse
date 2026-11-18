#!/bin/sh
# Starts or manages the stack in real-data mode (compose.realdata.yml) after a pre-flight check. Arguments go to
# docker compose, for example:
#   scripts/realdata.sh --profile core --profile pipeline --profile identity up -d
#   scripts/realdata.sh --profile core ps
#   scripts/realdata.sh --check          the pre-flight only
# The check refuses to go on when a secret would fall back to a built-in dev value, the public addresses are not
# HTTPS, alerts have nowhere to go, or certificates are missing. It prints setting names, never values.
set -eu
cd "$(dirname "$0")/.."
problems=""
need() { grep -q "^$1=." .env 2>/dev/null || problems="$problems\n  - $1 is not set in .env${2:+ ($2)}"; }
value_has() { grep "^$1=" .env 2>/dev/null | grep -q -- "$2"; }

[ -f .env ] || { echo "no .env: run scripts/init-env.sh"; exit 1; }
# Every setting the compose files fall back to a '-dev-only' value for must be set in .env.
for var in $(grep -h -o -E '\$\{[A-Z_]+:-[^}]*dev-only\}' docker-compose.yml compose/*.yml | sed -E 's/^\$\{([A-Z_]+):-.*/\1/' | sort -u); do
  need "$var" "it would fall back to a dev value"
  value_has "$var" "dev-only" && problems="$problems\n  - $var still holds a dev value"
done
need HDW_COLUMN_KEY "encrypts national IDs: scripts/init-env.sh adds it"
need HDW_KEYCLOAK_PUBLIC_URL "https://<host>:8443"
value_has HDW_KEYCLOAK_PUBLIC_URL "=https://" || problems="$problems\n  - HDW_KEYCLOAK_PUBLIC_URL must start with https://"
need HDW_PUBLIC_HOST "the server's name, as in its certificate"
need HDW_ALERT_SMTP "host:port of the mail server for alerts"
need HDW_ALERT_EMAIL_FROM
need HDW_ALERT_EMAIL_TO
value_has HDW_ALERT_SMTP "mailpit" && problems="$problems\n  - HDW_ALERT_SMTP points at the laptop mail catcher"
value_has HDW_PREDICTION_ALLOW_CANDIDATE "=true" && problems="$problems\n  - HDW_PREDICTION_ALLOW_CANDIDATE=true would let an unapproved model score"
# Every exchange partner needs its own client secret (exchange/partners.env).
for var in $(python3 -c "import json,re; [print('HDW_EXCHANGE_SECRET_'+re.sub(r'[^A-Z0-9]','_',p['org_id'])) for p in json.load(open('exchange/partners.json'))]"); do
  grep -q "^$var=." exchange/partners.env 2>/dev/null || problems="$problems\n  - $var is not set in exchange/partners.env (scripts/add-exchange-partner.sh --sync-secrets)"
done
[ -f certs/server/server.crt ] && [ -f certs/server/server.key ] || problems="$problems\n  - no certs/server/server.crt and server.key (scripts/make-certs.sh, or the server's own certificate)"
# Partner systems connect with client certificates (mutual TLS): the CA, its revocation list, and one valid certificate
# for every partner.
if [ -f certs/partners/ca.crt ] && [ -f certs/partners/crl.pem ]; then
  for org in $(python3 -c "import json; [print(p['org_id']) for p in json.load(open('exchange/partners.json'))]"); do
    awk -F'\t' -v cn="/CN=$org" '$1 == "V" && $6 == cn {ok=1} END {exit !ok}' certs/partner-ca/index.txt 2>/dev/null \
      || problems="$problems\n  - $org has no valid client certificate (scripts/partner-cert.sh issue $org)"
  done
else
  problems="$problems\n  - no partner CA (scripts/partner-cert.sh issue ORG-ID makes it with the first certificate)"
fi

if [ -n "$problems" ]; then
  printf "real-data pre-flight refused:%b\n" "$problems"
  exit 1
fi
echo "real-data pre-flight passed"
[ "${1:-}" = "--check" ] && exit 0   # pre-flight only (scripts/security-check.sh --realdata)
exec docker compose -f docker-compose.yml -f compose.realdata.yml "$@"
