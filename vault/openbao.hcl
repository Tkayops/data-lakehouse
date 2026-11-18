# OpenBao (profile vault, compose/vault.yml): secrets for the whole stack. One node, integrated storage in the volume
# openbao-data, HTTPS with the local CA's certificate (scripts/make-certs.sh: certs/openbao). Sealed at every start:
# scripts/bao.sh unseal (on a server, key holders unseal it together; see the README).
ui            = false
disable_mlock = true
api_addr      = "https://openbao:8200"

cluster_addr  = "https://openbao:8201"

# Integrated storage (Raft), one node. Production: three nodes, so the vault survives losing one.
storage "raft" {
  path    = "/openbao/file"
  node_id = "openbao-1"
}

listener "tcp" {
  address       = "0.0.0.0:8200"
  tls_cert_file = "/openbao/tls/node.crt"
  tls_key_file  = "/openbao/tls/node.key"
  tls_min_version = "tls12"
}
