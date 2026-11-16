"""Prometheus metrics. Scraped at /metrics inside the network; the gateway does not route this path."""
import os

from prometheus_client import CONTENT_TYPE_LATEST, CollectorRegistry, Counter, Histogram, generate_latest, multiprocess

REQUESTS = Counter("hdw_api_requests_total", "API requests by route template, method and status", ["route", "method", "status"])
LATENCY = Histogram("hdw_api_request_seconds", "API request duration", ["route"],
                    buckets=(0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10))
DECISIONS = Counter("hdw_policy_decisions_total", "Policy decisions", ["allowed"])
POLICY_ERRORS = Counter("hdw_policy_errors_total", "Requests refused because the policy engine was unavailable")
AUDIT_FAILURES = Counter("hdw_audit_failures_total", "Requests refused because the audit event could not be written")


def render() -> tuple[bytes, str]:
    # Uvicorn runs several workers; multiprocess mode merges their counters into one scrape.
    if os.environ.get("PROMETHEUS_MULTIPROC_DIR"):
        registry = CollectorRegistry()
        multiprocess.MultiProcessCollector(registry)
        return generate_latest(registry), CONTENT_TYPE_LATEST
    return generate_latest(), CONTENT_TYPE_LATEST
