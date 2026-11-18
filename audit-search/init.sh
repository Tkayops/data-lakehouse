#!/bin/sh
# Audit search set-up (service audit-search-init, after OpenSearch starts; idempotent, prints no secret):
#   roles   hdw_shipper        write the hdw-* audit indices (Fluent Bit)
#           hdw_audit_reader   read them (the Data API's /api/v1/audit/search, for auditors)
#   users   shipper, auditor   passwords from OPENSEARCH_SHIPPER_PASSWORD and OPENSEARCH_AUDITOR_PASSWORD
#   retention  ISM policy hdw-audit-retention: hdw-* indices are deleted 7 years after they were created
#              (governance.retention_policy, items audit.audit_event and pgaudit log)
#   templates  one replica-less index template for hdw-* (a single node)
set -eu
OS=https://opensearch:9200
call() {  # method path [json]
  curl -s -o /tmp/out -w '%{http_code}' --cacert /certs/ca.crt -u "admin:$OPENSEARCH_ADMIN_PASSWORD" -X "$1" \
       -H 'Content-Type: application/json' "$OS$2" ${3:+--data-binary "$3"}
}
for i in $(seq 1 90); do [ "$(call GET /_cluster/health)" = 200 ] && break; sleep 2; done
ok() { code=$1; shift; case "$code" in 2*) echo "audit-search-init: $*";; *) echo "audit-search-init: FAILED $* ($code): $(head -c 300 /tmp/out)"; exit 1;; esac; }

ok "$(call PUT /_plugins/_security/api/roles/hdw_shipper '{
  "cluster_permissions": ["cluster_monitor", "cluster_composite_ops", "indices:admin/template/get"],
  "index_permissions": [{"index_patterns": ["hdw-pgaudit-*", "hdw-api-audit-*"], "allowed_actions": ["crud", "create_index", "indices:admin/mapping/put"]}]}')" "role hdw_shipper"
ok "$(call PUT /_plugins/_security/api/roles/hdw_audit_reader '{
  "cluster_permissions": ["cluster_composite_ops_ro"],
  "index_permissions": [{"index_patterns": ["hdw-pgaudit-*", "hdw-api-audit-*"], "allowed_actions": ["read", "indices:admin/mappings/get"]}]}')" "role hdw_audit_reader"
for u in shipper auditor; do
  var=$(echo "OPENSEARCH_${u}_PASSWORD" | tr a-z A-Z)
  pw=$(printenv "$var")
  body=$(printf '{"password": "%s", "description": "%s"}' "$pw" "hdw $u")
  ok "$(call PUT "/_plugins/_security/api/internalusers/$u" "$body")" "user $u"
done
ok "$(call PUT /_plugins/_security/api/rolesmapping/hdw_shipper '{"users": ["shipper"]}')" "shipper -> hdw_shipper"
ok "$(call PUT /_plugins/_security/api/rolesmapping/hdw_audit_reader '{"users": ["auditor"]}')" "auditor -> hdw_audit_reader"

ok "$(call PUT /_index_template/hdw-audit '{"index_patterns": ["hdw-pgaudit-*", "hdw-api-audit-*"],
  "template": {"settings": {"number_of_shards": 1, "number_of_replicas": 0}}}')" "index template"
policy='{"policy": {"description": "Audit indices: kept 7 years (governance.retention_policy), then deleted",
  "default_state": "keep", "states": [
    {"name": "keep", "actions": [], "transitions": [{"state_name": "delete", "conditions": {"min_index_age": "2555d"}}]},
    {"name": "delete", "actions": [{"delete": {}}], "transitions": []}],
  "ism_template": [{"index_patterns": ["hdw-pgaudit-*", "hdw-api-audit-*"], "priority": 100}]}}'
code=$(call PUT /_plugins/_ism/policies/hdw-audit-retention "$policy")
if [ "$code" = 409 ]; then  # exists: update it in place
  seq=$(call GET /_plugins/_ism/policies/hdw-audit-retention >/dev/null; sed -n 's/.*"_seq_no":\([0-9]*\).*"_primary_term":\([0-9]*\).*/\1 \2/p' /tmp/out)
  code=$(call PUT "/_plugins/_ism/policies/hdw-audit-retention?if_seq_no=${seq% *}&if_primary_term=${seq#* }" "$policy")
fi
ok "$code" "retention policy hdw-audit-retention (7 years)"
