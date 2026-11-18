#!/bin/sh
# OpenSearch start-up: writes the security plugin's internal_users.yml with only the admin user, its password hashed
# from OPENSEARCH_ADMIN_PASSWORD (the image's demo users, with their published passwords, are not created), then runs
# the image's own entrypoint. Used on first start only: afterwards the users live in the security index.
set -eu
: "${OPENSEARCH_ADMIN_PASSWORD:?run scripts/init-env.sh, which adds it}"
sec=/usr/share/opensearch/config/opensearch-security
hash=$(/usr/share/opensearch/plugins/opensearch-security/tools/hash.sh -env OPENSEARCH_ADMIN_PASSWORD 2>/dev/null | tail -1)
case "$hash" in '$2'*) ;; *) echo "could not hash the admin password"; exit 1 ;; esac
cat > "$sec/internal_users.yml" <<YML
_meta:
  type: "internalusers"
  config_version: 2
admin:
  hash: "$hash"
  reserved: true
  backend_roles: ["admin"]
  description: "Administrator (audit-search-init only)"
YML
export DISABLE_INSTALL_DEMO_CONFIG=true
exec /usr/share/opensearch/opensearch-docker-entrypoint.sh "$@"
