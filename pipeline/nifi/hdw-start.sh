#!/bin/sh
# Points NiFi's TLS at the PEM certificate and key mounted at /certs (certs/nifi from scripts/make-certs.sh), signed by
# the local CA, then hands over to the stock start script. Without them NiFi would make its own self-signed one.
set -eu
. /opt/nifi/scripts/common.sh
: "${NIFI_SENSITIVE_PROPS_KEY:?is not set: run scripts/init-env.sh}"
if [ ! -f /certs/node.crt ] || [ ! -f /certs/node.key ]; then
  echo "hdw-start: /certs/node.crt and node.key are missing: run scripts/make-certs.sh" >&2
  exit 1
fi
prop_replace nifi.security.keystoreType PEM
prop_replace nifi.security.keystore ''
prop_replace nifi.security.keystore.certificate /certs/node.crt
prop_replace nifi.security.keystore.privateKey /certs/node.key
prop_replace nifi.security.keystorePasswd ''
prop_replace nifi.security.keyPasswd ''
prop_replace nifi.security.truststoreType PEM
prop_replace nifi.security.truststore ''
prop_replace nifi.security.truststore.certificate /certs/ca.crt
prop_replace nifi.security.truststorePasswd ''
# The flow lives in its own volume (nifi-flow), so the image's conf directory can change with an upgrade.
prop_replace nifi.flow.configuration.file ./flow/flow.json.gz
prop_replace nifi.flow.configuration.archive.dir ./flow/archive/
exec /opt/nifi/scripts/start.sh
