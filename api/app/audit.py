"""FHIR AuditEvent for every request, written to Kafka and acknowledged by all in-sync replicas.
A Kafka Connect sink loads the topic into audit.audit_event. If the write fails, the request fails."""
import asyncio
import json
import time
import uuid

from aiokafka import AIOKafkaProducer

from .config import Settings
from .errors import AuditUnavailable
from .metrics import AUDIT_FAILURES

_STR = ["action", "outcome", "subject_id", "subject_roles", "org_id", "purpose", "client_ip", "method", "path",
        "resource_kind", "resource_type", "patient_id", "access_level", "alerts", "reasons", "request_id"]
# Kafka Connect JSON schema, so the JDBC sink can map fields to columns.
SCHEMA = {
    "type": "struct", "name": "hdw.audit_event", "optional": False,
    "fields": [
        {"field": "event_id", "type": "string", "optional": False},
        {"field": "recorded_at", "type": "int64", "optional": False, "name": "org.apache.kafka.connect.data.Timestamp", "version": 1},
        *({"field": f, "type": "string", "optional": f not in ("action", "outcome")} for f in _STR),
        {"field": "record_count", "type": "int32", "optional": True},
    ],
}


class AuditLog:
    def __init__(self, s: Settings):
        self.s = s
        self.producer: AIOKafkaProducer | None = None

    async def start(self):
        self.producer = AIOKafkaProducer(
            bootstrap_servers=self.s.kafka_bootstrap, acks="all", enable_idempotence=True,
            value_serializer=lambda v: json.dumps(v, separators=(",", ":")).encode(),
            request_timeout_ms=int(self.s.audit_timeout_s * 1000))
        await self.producer.start()

    async def close(self):
        if self.producer is not None:
            await self.producer.stop()

    async def record(self, **f) -> str:
        event_id = str(uuid.uuid4())
        payload = {"event_id": event_id, "recorded_at": int(time.time() * 1000), "record_count": f.get("record_count")}
        for k in _STR:
            v = f.get(k)
            payload[k] = json.dumps(v) if isinstance(v, (list, dict)) else (None if v is None else str(v))
        try:
            await asyncio.wait_for(
                self.producer.send_and_wait(self.s.audit_topic, {"schema": SCHEMA, "payload": payload}, key=event_id.encode()),
                timeout=self.s.audit_timeout_s)
        except Exception:
            AUDIT_FAILURES.inc()
            raise AuditUnavailable() from None
        return event_id
