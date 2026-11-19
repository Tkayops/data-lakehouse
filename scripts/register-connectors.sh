#!/bin/sh
# Creates or updates every Kafka Connect connector in pipeline/connect/ (idempotent).
set -eu
CONNECT_URL=${CONNECT_URL:-http://localhost:8083}
cd "$(dirname "$0")/../pipeline/connect"
# Kafka Connect takes a minute or two to start; wait for it (up to 3 minutes).
i=0
until curl -sf "$CONNECT_URL/" >/dev/null 2>&1; do
  i=$((i + 1))
  [ "$i" -le 90 ] || { echo "Kafka Connect is not answering at $CONNECT_URL; check: docker compose ps connect"; exit 1; }
  [ "$i" -eq 1 ] && echo "waiting for Kafka Connect at $CONNECT_URL ..."
  sleep 2
done
# HDW_KAFKA_REPLICATION_FACTOR (3 with compose.kafka-cluster.yml) sets the replication of the topics the source
# connectors create; the files say 1, for the single laptop broker.
for f in *.json; do
  name=${f%.json}
  body=$(python3 -c "
import json, os, sys
c = json.load(open(sys.argv[1]))
rf = os.environ.get('HDW_KAFKA_REPLICATION_FACTOR')
if rf and 'topic.creation.default.replication.factor' in c:
    c['topic.creation.default.replication.factor'] = rf
print(json.dumps(c))" "$f")
  code=$(printf '%s' "$body" | curl -s -o /tmp/hdw-connect-$name.out -w '%{http_code}' -X PUT -H 'Content-Type: application/json' \
         --data @- "$CONNECT_URL/connectors/$name/config")
  echo "$name: HTTP $code"
  [ "$code" -lt 300 ] || { cat /tmp/hdw-connect-$name.out; echo; exit 1; }
done
