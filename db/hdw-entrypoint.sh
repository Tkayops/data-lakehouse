#!/bin/sh
# Warehouse start-up: turns TLS on when certs/server is mounted at /tls, makes the log directory (a volume) the
# server's, then hands over to the stock entrypoint.
# PostgreSQL refuses a key it does not own or that others can read, so the files are copied with the right owner
# and mode first (the mount is read-only and owned by the host user).
set -eu
if [ -f /tls/server.crt ] && [ -f /tls/server.key ]; then
  dir=/var/run/postgresql/tls
  mkdir -p "$dir"
  cp /tls/server.crt /tls/server.key "$dir/"
  [ -f /tls/ca.crt ] && cp /tls/ca.crt "$dir/"
  chown -R postgres:postgres "$dir"
  chmod 600 "$dir/server.key"
  set -- "$@" -c ssl=on -c "ssl_cert_file=$dir/server.crt" -c "ssl_key_file=$dir/server.key" -c ssl_min_protocol_version=TLSv1.2
fi
if [ -d /var/log/postgresql/hdw ]; then
  chown postgres:postgres /var/log/postgresql/hdw
  chmod 755 /var/log/postgresql/hdw
fi
exec docker-entrypoint.sh "$@"
