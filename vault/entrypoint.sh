#!/bin/sh
# OpenBao start-up: copies the TLS certificate and key (mounted read-only, owned by the host user) to a directory the
# openbao user owns, then runs the image's entrypoint, which drops root and starts the server.
set -eu
mkdir -p /openbao/tls
cp /certs/node.crt /certs/node.key /certs/ca.crt /openbao/tls/
chown -R openbao:openbao /openbao/tls
chmod 600 /openbao/tls/node.key
exec docker-entrypoint.sh "$@"
