#!/bin/sh
# Makes a local certificate authority and a server certificate for TLS (real-data mode: compose.realdata.yml, and the
# warehouse database in every mode). Writes ./certs, which git ignores, and never overwrites existing files:
#   certs/ca/      the authority's key and certificate: stays on this machine, never mounted into a container
#   certs/server/  server.crt, server.key and ca.crt: what the warehouse and the TLS proxy read
#   certs/opensearch/  node.crt, node.key (PKCS#8) and ca.crt: OpenSearch (profile audit-search)
#   certs/openbao/     node.crt, node.key and ca.crt: OpenBao (profile vault)
#   certs/nifi/        node.crt, node.key (PKCS#8) and ca.crt: NiFi (profile nifi)
#
#   scripts/make-certs.sh                       names: localhost and the service names inside Docker
#   HDW_PUBLIC_HOST=data.hospital.example scripts/make-certs.sh   adds the server's own name
#
# On a real server, use a certificate from the hospital's or a public CA instead: put it in certs/server/server.crt
# and certs/server/server.key, and its chain in certs/server/ca.crt. Browsers trust the local CA only once it is imported.
set -eu
cd "$(dirname "$0")/.."
mkdir -p certs/ca certs/server
umask 077
cd certs
if [ ! -f ca/ca.key ]; then
  openssl req -x509 -newkey rsa:3072 -nodes -days 1095 -keyout ca/ca.key -out ca/ca.crt \
    -subj "/CN=Data Lakehouse local CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
  echo "made certs/ca/ca.crt (local certificate authority)"
fi
if [ ! -f server/server.key ]; then
  san="DNS:localhost,DNS:warehouse,DNS:keycloak,DNS:tls-proxy,DNS:apisix,IP:127.0.0.1"
  [ -n "${HDW_PUBLIC_HOST:-}" ] && san="$san,DNS:$HDW_PUBLIC_HOST"
  openssl req -newkey rsa:3072 -nodes -keyout server/server.key -out server.csr -subj "/CN=${HDW_PUBLIC_HOST:-localhost}" 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nkeyUsage=critical,digitalSignature,keyEncipherment\n' "$san" > server.ext
  openssl x509 -req -in server.csr -CA ca/ca.crt -CAkey ca/ca.key -CAcreateserial -days 397 -out server/server.crt \
    -extfile server.ext 2>/dev/null
  rm -f server.csr server.ext
  cp ca/ca.crt server/ca.crt
  echo "made certs/server/server.crt for: $san"
fi
# Audit search (profile audit-search): OpenSearch's own certificate, for its HTTPS port and node transport.
# OpenSearch reads only PKCS#8 keys.
if [ ! -f opensearch/node.key ]; then
  mkdir -p opensearch
  openssl req -newkey rsa:3072 -nodes -keyout opensearch/node.rsa -out opensearch.csr -subj "/CN=opensearch" 2>/dev/null
  printf 'subjectAltName=DNS:opensearch,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth,clientAuth\nkeyUsage=critical,digitalSignature,keyEncipherment\n' > opensearch.ext
  openssl x509 -req -in opensearch.csr -CA ca/ca.crt -CAkey ca/ca.key -CAcreateserial -days 397 -out opensearch/node.crt \
    -extfile opensearch.ext 2>/dev/null
  openssl pkcs8 -topk8 -nocrypt -in opensearch/node.rsa -out opensearch/node.key
  rm -f opensearch.csr opensearch.ext opensearch/node.rsa
  cp ca/ca.crt opensearch/ca.crt
  chmod 600 opensearch/node.key
  chmod 644 opensearch/node.crt opensearch/ca.crt
  echo "made certs/opensearch/node.crt (audit search)"
fi
# Secrets vault (profile vault): OpenBao's certificate for its HTTPS API.
if [ ! -f openbao/node.key ]; then
  mkdir -p openbao
  openssl req -newkey rsa:3072 -nodes -keyout openbao/node.key -out openbao.csr -subj "/CN=openbao" 2>/dev/null
  printf 'subjectAltName=DNS:openbao,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nkeyUsage=critical,digitalSignature,keyEncipherment\n' > openbao.ext
  openssl x509 -req -in openbao.csr -CA ca/ca.crt -CAkey ca/ca.key -CAcreateserial -days 397 -out openbao/node.crt \
    -extfile openbao.ext 2>/dev/null
  rm -f openbao.csr openbao.ext
  cp ca/ca.crt openbao/ca.crt
  chmod 600 openbao/node.key
  chmod 644 openbao/node.crt openbao/ca.crt
  echo "made certs/openbao/node.crt (secrets vault)"
fi
# NiFi (profile nifi): its HTTPS certificate, PEM, read by NiFi's own user (uid 1000).
if [ ! -f nifi/node.key ]; then
  mkdir -p nifi
  openssl req -newkey rsa:3072 -nodes -keyout nifi/node.rsa -out nifi.csr -subj "/CN=nifi" 2>/dev/null
  printf 'subjectAltName=DNS:nifi,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nkeyUsage=critical,digitalSignature,keyEncipherment\n' > nifi.ext
  openssl x509 -req -in nifi.csr -CA ca/ca.crt -CAkey ca/ca.key -CAcreateserial -days 397 -out nifi/node.crt \
    -extfile nifi.ext 2>/dev/null
  openssl pkcs8 -topk8 -nocrypt -in nifi/node.rsa -out nifi/node.key
  rm -f nifi.csr nifi.ext nifi/node.rsa
  cp ca/ca.crt nifi/ca.crt
  chmod 600 nifi/node.key
  chmod 644 nifi/node.crt nifi/ca.crt
  echo "made certs/nifi/node.crt (NiFi)"
fi
chmod 600 ca/ca.key server/server.key
chmod 644 ca/ca.crt server/server.crt server/ca.crt
