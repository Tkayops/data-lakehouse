#!/bin/sh
# Client certificates for partner systems (mutual TLS, checklist 4.6). Partners reach the gateway on the TLS proxy's
# partner port (9445, real-data mode) only with a certificate from this partner CA, whose common name is their
# org_id; the gateway then refuses a partner token whose org_id differs from the certificate's (gateway/apisix).
#
#   scripts/partner-cert.sh issue ORG-ID [--csr partner.csr]   a certificate for 397 days; without --csr this also
#                                                               makes the key (send both to the partner securely)
#   scripts/partner-cert.sh revoke ORG-ID                      revoke it (scripts/remove-exchange-partner.sh runs this)
#   scripts/partner-cert.sh list                               issued certificates and their state
#
# Writes ./certs (git-ignored):
#   certs/partner-ca/         the partner CA's key, database and certificate: stays on this machine
#   certs/partners/           ca.crt and crl.pem: what the TLS proxy reads (re-read on every issue and revoke)
#   certs/partners/issued/ORG-ID/   the partner's certificate (and key, when made here)
# Better: the partner makes its own key and sends a certificate request (--csr), so its key never leaves it.
set -eu
cd "$(dirname "$0")/.."
umask 077
ca=certs/partner-ca
out=certs/partners
mkdir -p "$ca/newcerts" "$out/issued"
if [ ! -f "$ca/ca.key" ]; then
  openssl req -x509 -newkey rsa:3072 -nodes -days 1825 -keyout "$ca/ca.key" -out "$ca/ca.crt" \
    -subj "/CN=Data Lakehouse partner CA" -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
  : > "$ca/index.txt"
  echo 1000 > "$ca/serial"
  echo 1000 > "$ca/crlnumber"
  echo "made $ca/ca.crt (partner certificate authority)"
fi
cat > "$ca/openssl.cnf" <<CNF
[ ca ]
default_ca = partners
[ partners ]
dir = $ca
database = \$dir/index.txt
new_certs_dir = \$dir/newcerts
certificate = \$dir/ca.crt
private_key = \$dir/ca.key
serial = \$dir/serial
crlnumber = \$dir/crlnumber
default_md = sha256
default_days = 397
default_crl_days = 30
policy = only_cn
unique_subject = no
copy_extensions = none
[ only_cn ]
commonName = supplied
[ client ]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = clientAuth
CNF
crl() {
  openssl ca -config "$ca/openssl.cnf" -gencrl -out "$out/crl.pem" 2>/dev/null
  cp "$ca/ca.crt" "$out/ca.crt"
  chmod 644 "$out/crl.pem" "$out/ca.crt"
  # A running TLS proxy re-reads the CA and the revocation list.
  for c in $(docker ps -q --filter label=com.docker.compose.service=tls-proxy 2>/dev/null); do
    docker exec "$c" nginx -s reload && echo "TLS proxy reloaded"
  done
}
check_org() { case "$1" in ORG-*) ;; *) echo "ORG-ID must look like ORG-XYZ"; exit 1 ;; esac
              case "$1" in *[!A-Z0-9-]*) echo "ORG-ID may contain A-Z, 0-9 and - only"; exit 1 ;; esac; }

case "${1:-}" in
  issue)
    org=${2:?usage: scripts/partner-cert.sh issue ORG-ID [--csr file]}
    check_org "$org"
    dir="$out/issued/$org"
    mkdir -p "$dir"
    if [ "${3:-}" = "--csr" ]; then
      cp "${4:?--csr needs a file}" "$dir/request.csr"
    else
      openssl req -newkey rsa:3072 -nodes -keyout "$dir/client.key" -out "$dir/request.csr" -subj "/CN=$org" 2>/dev/null
    fi
    cn=$(openssl req -in "$dir/request.csr" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= *//p')
    [ "$cn" = "$org" ] || { echo "the request's common name is '$cn', not $org"; exit 1; }
    openssl ca -batch -config "$ca/openssl.cnf" -extensions client -in "$dir/request.csr" -out "$dir/client.crt" \
      -notext 2>/dev/null
    cp "$ca/ca.crt" "$dir/ca.crt"
    chmod 644 "$dir/client.crt" "$dir/ca.crt"
    crl
    echo "issued $dir/client.crt for $org (serial $(openssl x509 -in "$dir/client.crt" -noout -serial | cut -d= -f2))"
    ;;
  revoke)
    org=${2:?usage: scripts/partner-cert.sh revoke ORG-ID}
    check_org "$org"
    n=0
    # Every valid certificate with this common name (an organisation may have had more than one).
    for serial in $(awk -F'\t' -v cn="/CN=$org" '$1 == "V" && $6 == cn {print $4}' "$ca/index.txt"); do
      openssl ca -config "$ca/openssl.cnf" -revoke "$ca/newcerts/$serial.pem" -crl_reason cessationOfOperation 2>/dev/null
      n=$((n + 1))
    done
    crl
    rm -f "$out/issued/$org/client.key"
    echo "revoked $n certificate(s) for $org; the TLS proxy refuses them from now on"
    ;;
  list)
    [ -s "$ca/index.txt" ] || { echo "no partner certificates issued"; exit 0; }
    awk -F'\t' '{state = ($1 == "V") ? "valid" : ($1 == "R") ? "revoked" : $1; sub("/CN=", "", $6);
                 printf "%-20s %-8s serial %s, expires %s\n", $6, state, $4, $2}' "$ca/index.txt"
    ;;
  *)
    sed -n '2,15p' "$0"; exit 1 ;;
esac
