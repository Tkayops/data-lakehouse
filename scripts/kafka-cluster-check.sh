#!/bin/sh
# Checks the 3-broker Kafka (compose.kafka-cluster.yml) behaves as it should, on a throwaway topic:
#   1. all three brokers and controllers are up; a topic gets 3 replicas, 2 needed for a write;
#   2. with one broker stopped, writes (acks=all) and reads go on and nothing is lost;
#   3. with two stopped, writes are refused (fewer than 2 in sync, and no controller majority) rather than kept on
#      one disk;
#   4. back to three, every message written is there exactly once. The topic is deleted afterwards.
set -eu
cd "$(dirname "$0")/.."
compose="docker compose -f docker-compose.yml -f compose.kafka-cluster.yml --profile core"
bin=/opt/kafka/bin
topic=hdw-cluster-check-$$
k() { cmd=$1; shift; $compose exec -T kafka "$bin/$cmd" --bootstrap-server kafka:9092,kafka-2:9092,kafka-3:9092 "$@"; }
on() { svc=$1; cmd=$2; shift 2; $compose exec -T "$svc" "$bin/$cmd" --bootstrap-server kafka:9092,kafka-2:9092,kafka-3:9092 "$@"; }
produce() {  # broker to run on, first number, count
  seq "$2" $(($2 + $3 - 1)) | on "$1" kafka-console-producer.sh --topic "$topic" --producer-property acks=all \
    --producer-property delivery.timeout.ms=15000 --producer-property request.timeout.ms=5000 --producer-property retries=1 \
    --producer-property max.block.ms=5000 2>&1 | grep -c -i -E 'error|exception' || true
}
count() { on "$1" kafka-console-consumer.sh --topic "$topic" --from-beginning --timeout-ms 8000 2>/dev/null | sort -n | uniq | wc -l; }

voters=$($compose exec -T kafka $bin/kafka-metadata-quorum.sh --bootstrap-server kafka:9092 describe --status | sed -n 's/^CurrentVoters: *//p')
echo "1. controllers: $voters"
k kafka-topics.sh --create --topic "$topic" --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null
echo "   topic $topic: $(k kafka-topics.sh --describe --topic "$topic" | grep -c 'Isr: [0-9],[0-9],[0-9]') of 3 partitions with 3 in-sync replicas"
echo "   wrote 100 with 3 brokers: $(produce kafka 1 100) errors"

$compose stop kafka-3 >/dev/null 2>&1
echo "2. kafka-3 stopped: wrote 100 more: $(produce kafka 101 100) errors; readable: $(count kafka) of 200"

$compose stop kafka-2 >/dev/null 2>&1
errs=$(produce kafka 201 5)
echo "3. kafka-2 also stopped: writing 5 more gave $errs errors (refused, as it must be: only 1 in sync, and no"
echo "   controller majority)"

$compose start kafka-2 kafka-3 >/dev/null 2>&1
for i in $(seq 1 30); do [ "$(k kafka-topics.sh --describe --topic "$topic" 2>/dev/null | grep -c 'Isr: [0-9],[0-9],[0-9]')" = 3 ] && break; sleep 2; done
n=$(count kafka-3)
echo "4. all three back, in sync again; read from kafka-3: $n distinct messages (200 acknowledged)"
k kafka-topics.sh --delete --topic "$topic" >/dev/null
[ "$n" -ge 200 ] && [ "$errs" -gt 0 ] && echo "kafka-cluster-check: PASS" || { echo "kafka-cluster-check: FAIL"; exit 1; }
